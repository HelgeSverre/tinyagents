//! A line-framed SSE parser. Feed raw bytes; get an event per blank-line
//! terminator. `event:` and `data:` are the only fields that matter.

pub struct Event {
    #[allow(dead_code)]
    pub name: Option<String>,
    pub data: String,
}

pub struct Sse {
    buf: String,
    cur_event: Option<String>,
    cur_data: String,
}

impl Sse {
    pub fn new() -> Sse {
        Sse {
            buf: String::new(),
            cur_event: None,
            cur_data: String::new(),
        }
    }

    pub fn feed(&mut self, chunk: &str, on_event: &mut dyn FnMut(&Event)) {
        self.buf.push_str(chunk);
        loop {
            let Some(i) = self.buf.find('\n') else {
                break;
            };
            let mut line = self.buf[..i].to_string();
            self.buf.drain(..=i);
            if line.ends_with('\r') {
                line.pop();
            }
            self.line(&line, on_event);
        }
    }

    /// Dispatch any event left unterminated when the stream ends.
    pub fn finish(&mut self, on_event: &mut dyn FnMut(&Event)) {
        if !self.buf.is_empty() {
            let line = std::mem::take(&mut self.buf);
            let line = line.strip_suffix('\r').unwrap_or(&line).to_string();
            self.line(&line, on_event);
        }
        self.dispatch(on_event);
    }

    fn dispatch(&mut self, on_event: &mut dyn FnMut(&Event)) {
        if !self.cur_data.is_empty() || self.cur_event.is_some() {
            let ev = Event {
                name: self.cur_event.take(),
                data: std::mem::take(&mut self.cur_data),
            };
            on_event(&ev);
        }
    }

    fn line(&mut self, line: &str, on_event: &mut dyn FnMut(&Event)) {
        if line.is_empty() {
            self.dispatch(on_event);
            return;
        }
        if line.starts_with(':') {
            return; // comment / keepalive
        }
        let Some(i) = line.find(':') else {
            return;
        };
        let field = &line[..i];
        let rest = &line[i + 1..];
        let rest = rest.strip_prefix(' ').unwrap_or(rest);
        match field {
            "event" => self.cur_event = Some(rest.to_string()),
            "data" => {
                if !self.cur_data.is_empty() {
                    self.cur_data.push('\n');
                }
                self.cur_data.push_str(rest);
            }
            _ => {}
        }
    }
}
