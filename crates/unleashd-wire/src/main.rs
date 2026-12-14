//! Writes shared/src/generated/wire.ts (see lib.rs). Exits non-zero, writing nothing, when a wire
//! type breaks a rule.

fn main() {
    match unleashd_wire::render() {
        Ok(text) => {
            let path = unleashd_wire::output_path();
            if let Err(error) = std::fs::write(&path, text) {
                eprintln!("{}: {error}", path.display());
                std::process::exit(1);
            }
            println!("wrote {}", unleashd_wire::OUTPUT);
        }
        Err(errors) => {
            eprintln!("the wire types break a rule; nothing written:");
            for error in errors {
                eprintln!("  {error}");
            }
            std::process::exit(1);
        }
    }
}
