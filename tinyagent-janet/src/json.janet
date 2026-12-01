# Idiomatic Janet PEG JSON parser & encoder
# Uses :null keyword for JSON null (distinct from nil for missing keys)

(defn- unescape-json-str [raw]
  (def n (length raw))
  (def buf (buffer/new n))
  (var i 0)
  (while (< i n)
    (def c (get raw i))
    (if (= c (chr "\\"))
      (do
        (++ i)
        (when (< i n)
          (def e (get raw i))
          (++ i)
          (case e
            (chr "\"") (buffer/push-byte buf (chr "\""))
            (chr "\\") (buffer/push-byte buf (chr "\\"))
            (chr "/")  (buffer/push-byte buf (chr "/"))
            (chr "b")  (buffer/push-byte buf 8)
            (chr "f")  (buffer/push-byte buf 12)
            (chr "n")  (buffer/push-byte buf 10)
            (chr "r")  (buffer/push-byte buf 13)
            (chr "t")  (buffer/push-byte buf 9)
            (chr "u")
            (when (<= (+ i 4) n)
              (var cp (scan-number (string "0x" (string/slice raw i (+ i 4)))))
              (+= i 4)
              (when (and cp (>= cp 0xd800) (<= cp 0xdbff)
                         (<= (+ i 6) n)
                         (= (get raw i) (chr "\\"))
                         (= (get raw (+ i 1)) (chr "u")))
                (def lo (scan-number (string "0x" (string/slice raw (+ i 2) (+ i 6)))))
                (when (and lo (>= lo 0xdc00) (<= lo 0xdfff))
                  (set cp (+ 0x10000 (blshift (- cp 0xd800) 10) (- lo 0xdc00)))
                  (+= i 6)))
              (utf8-encode-cp (or cp 0xfffd) buf))
            (buffer/push-byte buf e))))
      (do (buffer/push-byte buf c) (++ i))))
  (string buf))

(def- json-peg
  (peg/compile
    ~{:ws (any (set " \t\r\n"))
      :hex (range "09" "af" "AF")
      :esc (* "\\" (+ (set "\"\\/bfnrt") (* "u" :hex :hex :hex :hex)))
      :str (/ (* "\"" '(any (+ :esc (if-not (set "\"\\") 1))) "\"") ,unescape-json-str)
      :num (/ '(* (? "-") (+ "0" (* (range "19") (any (range "09"))))
                 (? (* "." (some (range "09"))))
                 (? (* (set "eE") (? (set "+-")) (some (range "09")))))
              ,scan-number)
      :bool (+ (/ "true" true) (/ "false" false))
      :null (/ "null" :null)
      :arr (group (* "[" :ws (? (* :val (any (* :ws "," :ws :val)))) :ws "]"))
      :pair (* :str :ws ":" :ws :val)
      :obj (/ (group (* "{" :ws (? (* :pair (any (* :ws "," :ws :pair)))) :ws "}"))
              ,(fn [kvs]
                 (def t @{})
                 (var i 0)
                 (while (< i (length kvs))
                   (put t (get kvs i) (get kvs (+ i 1)))
                   (+= i 2))
                 t))
      :val (* :ws (+ :obj :arr :str :num :bool :null) :ws)
      :main (* :val -1)}))

(defn json-decode [s]
  (try
    (let [m (peg/match json-peg s)]
      (if (and m (> (length m) 0)) (get m 0) nil))
    ([_] nil)))

(defn- json-escape-into [s buf]
  (buffer/push-byte buf (chr "\""))
  (for i 0 (length s)
    (def c (get s i))
    (case c
      (chr "\"") (buffer/push-string buf "\\\"")
      (chr "\\") (buffer/push-string buf "\\\\")
      8  (buffer/push-string buf "\\b")
      12 (buffer/push-string buf "\\f")
      10 (buffer/push-string buf "\\n")
      13 (buffer/push-string buf "\\r")
      9  (buffer/push-string buf "\\t")
      (if (< c 32)
        (buffer/push-string buf (string/format "\\u%04x" c))
        (buffer/push-byte buf c))))
  (buffer/push-byte buf (chr "\"")))

(defn json-encode-into [v buf]
  (cond
    (or (nil? v) (= v :null)) (buffer/push-string buf "null")
    (boolean? v) (buffer/push-string buf (if v "true" "false"))
    (number? v) (buffer/push-string buf (string v))
    (or (string? v) (buffer? v)) (json-escape-into v buf)
    (keyword? v) (json-escape-into (string v) buf)
    (indexed? v)
    (do
      (buffer/push-byte buf (chr "["))
      (for i 0 (length v)
        (when (> i 0) (buffer/push-byte buf (chr ",")))
        (json-encode-into (get v i) buf))
      (buffer/push-byte buf (chr "]")))
    (dictionary? v)
    (do
      (buffer/push-byte buf (chr "{"))
      (var first true)
      (eachp [k val] v
        (when (not first) (buffer/push-byte buf (chr ",")))
        (set first false)
        (json-escape-into (string k) buf)
        (buffer/push-byte buf (chr ":"))
        (json-encode-into val buf))
      (buffer/push-byte buf (chr "}")))
    (buffer/push-string buf "null")))

(defn json-encode [v]
  (def buf @"")
  (json-encode-into v buf)
  (string buf))
