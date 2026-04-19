(* SSE line-framed parser. Feed raw bytes; invoke [on_event] per event.
   An event is a record with optional name + concatenated data payload. *)

type event = { name : string option; data : string }

type t = {
  mutable buf : string;             (* unparsed leftover *)
  mutable cur_event : string option;
  mutable cur_data : Buffer.t;
  on_event : event -> unit;
}

let create ~on_event = {
  buf = "";
  cur_event = None;
  cur_data = Buffer.create 256;
  on_event;
}

let dispatch p =
  if Buffer.length p.cur_data > 0 || p.cur_event <> None then
    p.on_event { name = p.cur_event; data = Buffer.contents p.cur_data };
  p.cur_event <- None;
  Buffer.clear p.cur_data

let process_line p line =
  if line = "" then dispatch p
  else if Util.starts_with ~prefix:":" line then ()  (* comment *)
  else
    let colon =
      try Some (String.index line ':') with Not_found -> None
    in
    match colon with
    | None -> ()  (* malformed; ignore *)
    | Some i ->
        let field = String.sub line 0 i in
        let rest  = String.sub line (i + 1) (String.length line - i - 1) in
        let rest  =
          if String.length rest > 0 && rest.[0] = ' '
          then String.sub rest 1 (String.length rest - 1) else rest
        in
        (match field with
         | "event" -> p.cur_event <- Some rest
         | "data"  ->
             if Buffer.length p.cur_data > 0 then Buffer.add_char p.cur_data '\n';
             Buffer.add_string p.cur_data rest
         | _ -> ())

let feed p chunk =
  let s = p.buf ^ chunk in
  let rec loop start =
    match try Some (String.index_from s start '\n') with Not_found -> None with
    | None ->
        p.buf <- String.sub s start (String.length s - start)
    | Some i ->
        let line = String.sub s start (i - start) in
        let line = if Util.ends_with ~suffix:"\r" line
                   then String.sub line 0 (String.length line - 1)
                   else line in
        process_line p line;
        loop (i + 1)
  in
  loop 0
