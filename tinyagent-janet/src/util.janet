# Core utilities for tinyagent-janet

(defn out-str [s] (ta/write-fd 1 s))
(defn err-str [s] (ta/write-fd 2 s))

(defn env-non-empty [k]
  (def v (os/getenv k))
  (if (and v (> (length v) 0)) v nil))

(defn env-int [k defval]
  (def v (env-non-empty k))
  (if v
    (or (scan-number (string/trim v)) defval)
    defval))

(defn strip-trailing-slash [s]
  (var n (length s))
  (while (and (> n 1) (= (get s (- n 1)) (chr "/")))
    (-- n))
  (string/slice s 0 n))

(defn get-home-dir []
  (strip-trailing-slash (or (env-non-empty "HOME") "")))

(defn ensure-parent-dir [path]
  (var idx nil)
  (for i 0 (length path)
    (when (= (get path i) (chr "/")) (set idx i)))
  (when (and idx (> idx 0))
    (ta/mkdir-p-0700 (string/slice path 0 idx))))

(def- crockford "0123456789ABCDEFGHJKMNPQRSTVWXYZ")

(defn generate-ulid []
  (var ms (math/floor (ta/now-ms)))
  (def rbytes (ta/random-bytes 10))
  (def buf (buffer/new 26))
  # 10 chars from 48-bit ms (MSB first)
  (def ts-chars (array/new-filled 10 0))
  (for i 0 10
    (put ts-chars (- 9 i) (get crockford (mod ms 32)))
    (set ms (math/floor (/ ms 32))))
  (each c ts-chars (buffer/push-byte buf c))
  # 16 chars from 80-bit random (10 bytes)
  (for i 0 16
    (def bitpos (* i 5))
    (def bidx (math/floor (/ bitpos 8)))
    (def boff (mod bitpos 8))
    (def b0 (get rbytes bidx))
    (def b1 (if (< bidx 9) (get rbytes (+ bidx 1)) 0))
    (def combined (bor (blshift b0 8) b1))
    (def val (band (brshift combined (- 11 boff)) 31))
    (buffer/push-byte buf (get crockford val)))
  (string buf))

(defn generate-uuid []
  (def r (buffer (ta/random-bytes 16)))
  (put r 6 (bor (band (get r 6) 0x0f) 0x40))
  (put r 8 (bor (band (get r 8) 0x3f) 0x80))
  (def hex "0123456789abcdef")
  (def buf (buffer/new 36))
  (for i 0 16
    (when (or (= i 4) (= i 6) (= i 8) (= i 10))
      (buffer/push-byte buf (chr "-")))
    (def b (get r i))
    (buffer/push-byte buf (get hex (brshift b 4)))
    (buffer/push-byte buf (get hex (band b 15))))
  (string buf))

(defn format-count [n]
  (cond
    (< n 1000) (string n)
    (< n 1000000)
    (let [tenths (math/floor (/ (+ n 50) 100))
          whole (math/floor (/ tenths 10))
          frac (mod tenths 10)]
      (if (>= whole 1000) "1M"
        (if (= frac 0) (string whole "k") (string whole "." frac "k"))))
    (let [tenths (math/floor (/ (+ n 50000) 100000))
          whole (math/floor (/ tenths 10))
          frac (mod tenths 10)]
      (if (= frac 0) (string whole "M") (string whole "." frac "M")))))

(defn shorten-home [p]
  (def h (get-home-dir))
  (cond
    (= (length h) 0) p
    (= p h) "~"
    (and (string/has-prefix? h p) (= (get p (length h)) (chr "/")))
    (string "~" (string/slice p (length h)))
    p))

(defn utf8-decode-at [s i]
  (def n (length s))
  (if (>= i n) [0 0]
    (let [b0 (get s i)]
      (cond
        (< b0 0x80) [b0 1]
        (and (= (band b0 0xe0) 0xc0) (<= (+ i 2) n))
        [(bor (blshift (band b0 0x1f) 6) (band (get s (+ i 1)) 0x3f)) 2]
        (and (= (band b0 0xf0) 0xe0) (<= (+ i 3) n))
        [(bor (blshift (band b0 0x0f) 12)
              (blshift (band (get s (+ i 1)) 0x3f) 6)
              (band (get s (+ i 2)) 0x3f)) 3]
        (and (= (band b0 0xf8) 0xf0) (<= (+ i 4) n))
        [(bor (blshift (band b0 0x07) 18)
              (blshift (band (get s (+ i 1)) 0x3f) 12)
              (blshift (band (get s (+ i 2)) 0x3f) 6)
              (band (get s (+ i 3)) 0x3f)) 4]
        [0xfffd 1]))))

(defn utf8-encode-cp [cp buf]
  (cond
    (< cp 0x80) (buffer/push-byte buf cp)
    (< cp 0x800)
    (do (buffer/push-byte buf (bor 0xc0 (brshift cp 6)))
        (buffer/push-byte buf (bor 0x80 (band cp 0x3f))))
    (< cp 0x10000)
    (do (buffer/push-byte buf (bor 0xe0 (brshift cp 12)))
        (buffer/push-byte buf (bor 0x80 (band (brshift cp 6) 0x3f)))
        (buffer/push-byte buf (bor 0x80 (band cp 0x3f))))
    (do (buffer/push-byte buf (bor 0xf0 (brshift cp 18)))
        (buffer/push-byte buf (bor 0x80 (band (brshift cp 12) 0x3f)))
        (buffer/push-byte buf (bor 0x80 (band (brshift cp 6) 0x3f)))
        (buffer/push-byte buf (bor 0x80 (band cp 0x3f))))))

(defn rune-width [cp]
  (cond
    (or (and (>= cp 0x0300) (<= cp 0x036f))
        (and (>= cp 0x200b) (<= cp 0x200f))
        (and (>= cp 0xfe00) (<= cp 0xfe0f))) 0
    (or (and (>= cp 0x1100) (<= cp 0x115f))
        (and (>= cp 0x2e80) (<= cp 0x303e))
        (and (>= cp 0x3041) (<= cp 0x33ff))
        (and (>= cp 0x3400) (<= cp 0x4dbf))
        (and (>= cp 0x4e00) (<= cp 0x9fff))
        (and (>= cp 0xa000) (<= cp 0xa4cf))
        (and (>= cp 0xac00) (<= cp 0xd7a3))
        (and (>= cp 0xf900) (<= cp 0xfaff))
        (and (>= cp 0xfe30) (<= cp 0xfe4f))
        (and (>= cp 0xff00) (<= cp 0xff60))
        (and (>= cp 0xffe0) (<= cp 0xffe6))
        (and (>= cp 0x1f300) (<= cp 0x1f64f))
        (and (>= cp 0x1f900) (<= cp 0x1f9ff))
        (and (>= cp 0x20000) (<= cp 0x3fffd))) 2
    1))

(defn utf8-char-count [s]
  (var i 0) (var c 0) (def n (length s))
  (while (< i n)
    (let [[_ u] (utf8-decode-at s i)]
      (+= i u) (++ c)))
  c)

(defn count-lines-spec [s]
  (def n (length s))
  (if (= n 0) 0
    (do
      (var cnt 0)
      (for i 0 n (when (= (get s i) 10) (++ cnt)))
      (when (not= (get s (- n 1)) 10) (++ cnt))
      cnt)))

(defn truncate-chars [s maxc &opt ell]
  (default ell true)
  (var i 0) (var cnt 0) (def n (length s))
  (def buf @"")
  (while (< i n)
    (when (>= cnt maxc)
      (when ell (buffer/push-string buf "…"))
      (break))
    (let [[_ u] (utf8-decode-at s i)]
      (buffer/push-string buf (string/slice s i (+ i u)))
      (+= i u) (++ cnt)))
  (string buf))

(defn first-line-trunc [s maxc]
  (def nl (string/find "\n" s))
  (def fl (string/trim (if nl (string/slice s 0 nl) s)))
  (truncate-chars fl maxc true))

(defn trim-spaces [s]
  (var a 0) (var b (length s))
  (while (and (< a b) (or (= (get s a) 32) (= (get s a) 9))) (++ a))
  (while (and (> b a) (or (= (get s (- b 1)) 32) (= (get s (- b 1)) 9))) (-- b))
  (string/slice s a b))
