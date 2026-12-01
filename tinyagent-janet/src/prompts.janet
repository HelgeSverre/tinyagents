# Compile-time embedded prompts + PEG {{key}} template renderer

(defn render-system-prompt [agent vars]
  (def tmpl (or (get embedded-prompts agent) ""))
  (def peg
    (peg/compile
      ~{:key (* "{{" (any (set " \t")) '(to (* (any (set " \t")) "}}")) (any (set " \t")) "}}")
        :main (any (+ (/ :key ,(fn [k] (or (get vars k) (string "{{" k "}}"))))
                      '(if-not "{{" 1)))}))
  (string ;(or (peg/match peg tmpl) @[tmpl])))
