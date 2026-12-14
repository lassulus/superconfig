use rtl_spyserver::{rtlsdr::RtlOpener, Config, Server};
use std::net::TcpListener;
use std::process::exit;

const USAGE: &str = "usage: rtl-spyserver [options]
  --listen ADDR       [::]:5555
  --device INDEX      0
  --sample-rate HZ    2400000
  --frequency HZ      100000000  stick center until a client tunes
  --gain DB           30         tuner gain until a client sets one
  --ppm PPM           0          frequency correction";

fn main() {
    let mut listen = "[::]:5555".to_string();
    let mut opener = RtlOpener {
        index: 0,
        sample_rate: 2_400_000,
        ppm: 0,
    };
    let mut center = 100_000_000;
    let mut gain_db = 30.0;

    let mut args = std::env::args().skip(1);
    while let Some(flag) = args.next() {
        let Some(value) = args.next() else {
            eprintln!("{USAGE}");
            exit(2)
        };
        let ok = match flag.as_str() {
            "--listen" => {
                listen.clone_from(&value);
                true
            }
            "--device" => value.parse().map(|v| opener.index = v).is_ok(),
            "--sample-rate" => value.parse().map(|v| opener.sample_rate = v).is_ok(),
            "--frequency" => value.parse().map(|v| center = v).is_ok(),
            "--gain" => value.parse().map(|v| gain_db = v).is_ok(),
            "--ppm" => value.parse().map(|v| opener.ppm = v).is_ok(),
            _ => false,
        };
        if !ok {
            eprintln!("bad option {flag} {value}\n{USAGE}");
            exit(2)
        }
    }

    let listener = TcpListener::bind(&listen).unwrap_or_else(|e| {
        eprintln!("listen on {listen}: {e}");
        exit(1)
    });
    eprintln!("listening on {listen}");
    let cfg = Config {
        sample_rate: opener.sample_rate,
        center,
        gain_db,
    };
    if let Err(e) = Server::new(cfg, Box::new(opener)).serve(listener) {
        eprintln!("{e}");
        exit(1)
    }
}
