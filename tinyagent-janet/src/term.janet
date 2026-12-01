# Terminal capabilities, transcript rendering, and one-line UTF-8 prompt editor

(var stdin-tty false)
(var stdout-tty false)
(var interactive-tty false)
(var use-color false)

(defn term-init []
  (set stdin-tty (ta/isatty 0))
  (set stdout-tty (ta/isatty 1))
  (set interactive-tty (and stdin-tty stdout-tty))
  (set use-color
       (and stdout-tty
            (nil? (os/getenv "NO_COLOR"))
            (not= (os/getenv "TERM") "dumb")))
  (when stdin-tty (ta/term-save)))

(defn format-status-line [cwd agent model used ctx-win]
  (string (shorten-home cwd) " · " agent " · " model " · "
          (format-count used) "/" (format-count ctx-win)))

(defn print-status-line [s]
  (if use-color
    (out-str (string "\x1b[90m" s "\x1b[0m\n"))
    (out-str (string s "\n"))))

(defn print-agent-prefix [agent]
  (if use-color
    (let [col (case agent "explorer" "\x1b[1;35m" "planner" "\x1b[1;34m" "\x1b[1;36m")]
      (out-str (string col "[" agent "]\x1b[0m ")))
    (out-str (string "[" agent "] "))))

(defn print-tool-call [name arg]
  (if use-color
    (out-str (string "  \x1b[33m⊙ " name "(" arg ")\x1b[0m\n"))
    (out-str (string "  ⊙ " name "(" arg ")\n"))))

(defn print-tool-result [sum err-style]
  (if use-color
    (out-str (string (if err-style "\x1b[31m" "\x1b[90m") "    → " sum "\x1b[0m\n"))
    (out-str (string "    → " sum "\n"))))

(defn print-delegate-start [target brief]
  (def qbrief (json-encode brief))
  (if use-color
    (out-str (string "  \x1b[35m∘ delegate(" target ", " qbrief ")\x1b[0m\n"))
    (out-str (string "  ∘ delegate(" target ", " qbrief ")\n"))))

(defn print-delegate-end [sum err-style]
  (if use-color
    (out-str (string "  " (if err-style "\x1b[31m" "\x1b[35m") "∘ delegate → " sum "\x1b[0m\n"))
    (out-str (string "  ∘ delegate → " sum "\n"))))

(defn print-error-line [msg]
  (if use-color
    (out-str (string "\x1b[31merror: " msg "\x1b[0m\n"))
    (out-str (string "error: " msg "\n"))))

(defn print-cancelled-line []
  (if use-color
    (out-str "\x1b[33m[cancelled]\x1b[0m\n")
    (out-str "[cancelled]\n")))

# ── Prompt History & UTF-8 One-Line Editor ───────────────────────────────────
(def prompt-history @[])

(defn hist-add [s]
  (when (and (> (length s) 0)
             (or (= (length prompt-history) 0)
                 (not= (array/peek prompt-history) s)))
    (array/push prompt-history s)))

(defn- cps-to-utf8 [cps]
  (def buf @"")
  (each cp cps (utf8-encode-cp cp buf))
  (string buf))

(defn- utf8-to-cps [s]
  (def out @[])
  (var i 0) (def n (length s))
  (while (< i n)
    (let [[cp u] (utf8-decode-at s i)]
      (array/push out cp)
      (+= i u)))
  out)

(defn- width-range [cps from to]
  (var w 0)
  (for i from to (+= w (rune-width (get cps i))))
  w)

(defn- read-utf8-cp [b0]
  (def need
    (cond
      (= (band b0 0xe0) 0xc0) 2
      (= (band b0 0xf0) 0xe0) 3
      (= (band b0 0xf8) 0xf0) 4
      1))
  (def buf (buffer/new 4))
  (buffer/push-byte buf b0)
  (for _ 1 need
    (def b (ta/read-byte-timeout 50))
    (if (>= b 0) (buffer/push-byte buf b) (break)))
  (let [[cp _] (utf8-decode-at (string buf) 0)] cp))

(def- csi-peg
  (peg/compile
    ~(+ (/ "D" :left) (/ "C" :right) (/ "A" :up) (/ "B" :down)
        (/ (+ "H" "1~" "7~") :home)
        (/ (+ "F" "4~" "8~") :end)
        (/ "3~" :del)
        (/ "1;5D" :prev-word) (/ "1;5C" :next-word)
        (/ "200~" :paste))))

(defn- space-cp? [cp] (or (= cp 32) (= cp 9)))

(defn prompt-read-tty [status-line]
  (var cps @[])
  (var pos 0)
  (var hidx (length prompt-history))
  (var draft "")

  (defn redraw []
    (def cols (ta/term-cols))
    (def pcol 2)
    (var st 0)
    (while (and (< st pos) (>= (+ pcol (width-range cps st pos)) cols)) (++ st))
    (var en (length cps))
    (while (and (> en st) (> (+ pcol (width-range cps st en)) cols)) (-- en))
    (def curcol (+ pcol (width-range cps st pos)))
    (def buf @"")
    (buffer/push-string buf "\r\x1b[K")
    (buffer/push-string buf (if use-color "\x1b[1m>\x1b[0m " "> "))
    (for i st en (utf8-encode-cp (get cps i) buf))
    (buffer/push-string buf "\r")
    (when (> curcol 0) (buffer/push-string buf (string "\x1b[" curcol "C")))
    (out-str (string buf)))

  (defn insert-cp [cp]
    (array/insert cps pos cp)
    (++ pos))

  (defn prev-word []
    (var p pos)
    (while (and (> p 0) (space-cp? (get cps (- p 1)))) (-- p))
    (while (and (> p 0) (not (space-cp? (get cps (- p 1))))) (-- p))
    p)

  (defn next-word []
    (var p pos) (def n (length cps))
    (while (and (< p n) (not (space-cp? (get cps p)))) (++ p))
    (while (and (< p n) (space-cp? (get cps p))) (++ p))
    p)

  (defn kill-prev-word []
    (def target (prev-word))
    (when (< target pos)
      (array/remove cps target (- pos target))
      (set pos target)))

  (defn hist-up []
    (when (> hidx 0)
      (when (= hidx (length prompt-history)) (set draft (cps-to-utf8 cps)))
      (-- hidx)
      (set cps (utf8-to-cps (get prompt-history hidx)))
      (set pos (length cps))))

  (defn hist-down []
    (when (< hidx (length prompt-history))
      (++ hidx)
      (set cps (utf8-to-cps (if (= hidx (length prompt-history)) draft (get prompt-history hidx))))
      (set pos (length cps))))

  (defn consume-paste []
    (var prev-cr false)
    (while true
      (def b (ta/read-byte-timeout 5000))
      (when (< b 0) (break))
      (cond
        (= b 27)
        (do
          (set prev-cr false)
          (def b1 (ta/read-byte-timeout 50))
          (when (= b1 (chr "["))
            (def seq @"")
            (while true
              (def bc (ta/read-byte-timeout 50))
              (when (< bc 0) (break))
              (buffer/push-byte seq bc)
              (when (and (>= bc 0x40) (<= bc 0x7e)) (break)))
            (when (= (string seq) "201~") (break))))
        (= b 13) (do (insert-cp 32) (set prev-cr true))
        (= b 10) (do (when (not prev-cr) (insert-cp 32)) (set prev-cr false))
        (= b 9)  (do (insert-cp 32) (set prev-cr false))
        (< b 128) (do (set prev-cr false) (when (and (>= b 32) (not= b 127)) (insert-cp b)))
        (do (set prev-cr false) (insert-cp (read-utf8-cp b))))))

  (defn handle-esc []
    (def b1 (ta/read-byte-timeout 50))
    (when (< b1 0) (break))
    (cond
      (= b1 (chr "["))
      (do
        (def seq @"")
        (while true
          (def bc (ta/read-byte-timeout 50))
          (when (< bc 0) (break))
          (buffer/push-byte seq bc)
          (when (and (>= bc 0x40) (<= bc 0x7e)) (break)))
        (def m (peg/match csi-peg (string seq)))
        (when (and m (> (length m) 0))
          (case (get m 0)
            :left (when (> pos 0) (-- pos))
            :right (when (< pos (length cps)) (++ pos))
            :up (hist-up)
            :down (hist-down)
            :home (set pos 0)
            :end (set pos (length cps))
            :del (when (< pos (length cps)) (array/remove cps pos))
            :prev-word (set pos (prev-word))
            :next-word (set pos (next-word))
            :paste (consume-paste))))
      (= b1 (chr "O"))
      (case (ta/read-byte-timeout 50)
        (chr "D") (when (> pos 0) (-- pos))
        (chr "C") (when (< pos (length cps)) (++ pos))
        (chr "A") (hist-up)
        (chr "B") (hist-down)
        (chr "H") (set pos 0)
        (chr "F") (set pos (length cps)))
      (or (= b1 (chr "b")) (= b1 (chr "B"))) (set pos (prev-word))
      (or (= b1 (chr "f")) (= b1 (chr "F"))) (set pos (next-word))
      (or (= b1 127) (= b1 8)) (kill-prev-word)))

  (ta/term-raw)
  (out-str "\x1b[?2004h")
  (redraw)
  (var result nil)
  (while true
    (def b (ta/read-byte-timeout -1))
    (cond
      (= b -1) (do (out-str "\x1b[?2004l") (ta/term-restore) (set result nil) (break))
      (= b -3) (ta/sigint-clear)
      (or (= b 13) (= b 10))
      (do
        (out-str "\x1b[?2004l")
        (def txt (cps-to-utf8 cps))
        (out-str (string "\r\x1b[K" (if use-color "\x1b[1m>\x1b[0m " "> ") txt "\r\n"))
        (ta/term-restore)
        (set result txt)
        (break))
      (= b 3)
      (do
        (set pos (length cps))
        (redraw)
        (out-str "^C\r\n")
        (set cps @[]) (set pos 0) (set draft "") (set hidx (length prompt-history))
        (redraw))
      (= b 4)
      (if (= (length cps) 0)
        (do (out-str "\x1b[?2004l\r\n") (ta/term-restore) (set result nil) (break))
        (do (when (< pos (length cps)) (array/remove cps pos)) (redraw)))
      (= b 12)
      (do
        (out-str "\x1b[2J\x1b[H")
        (ta/term-restore)
        (print-status-line status-line)
        (ta/term-raw)
        (redraw))
      (or (= b 127) (= b 8)) (do (when (> pos 0) (-- pos) (array/remove cps pos)) (redraw))
      (= b 1) (do (set pos 0) (redraw))
      (= b 5) (do (set pos (length cps)) (redraw))
      (= b 2) (do (when (> pos 0) (-- pos)) (redraw))
      (= b 6) (do (when (< pos (length cps)) (++ pos)) (redraw))
      (= b 11) (do (array/remove cps pos (- (length cps) pos)) (redraw))
      (= b 21) (do (array/remove cps 0 pos) (set pos 0) (redraw))
      (= b 23) (do (kill-prev-word) (redraw))
      (= b 16) (do (hist-up) (redraw))
      (= b 14) (do (hist-down) (redraw))
      (= b 27) (do (handle-esc) (redraw))
      (and (>= b 32) (< b 127)) (do (insert-cp b) (redraw))
      (>= b 128) (do (insert-cp (read-utf8-cp b)) (redraw))))
  result)

(defn prompt-read-plain []
  (def buf @"")
  (var res nil)
  (while true
    (def b (ta/read-byte-timeout -1))
    (when (< b 0)
      (set res (if (> (length buf) 0) (string buf) nil))
      (break))
    (when (= b 10)
      (set res (string buf))
      (break))
    (when (not= b 13) (buffer/push-byte buf b)))
  res)

(defn prompt-read-line [status-line]
  (if interactive-tty (prompt-read-tty status-line) (prompt-read-plain)))
