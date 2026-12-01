//! tinyagent-rust — a minimal AI coding agent. Spec: ../SPECIFICATION.md.

mod agent;
mod app;
mod config;
mod editor;
mod provider;
mod runtime;
mod session;
mod signal;
mod term;
mod tools;
mod types;
mod ui;
mod util;

fn main() {
    app::main();
}
