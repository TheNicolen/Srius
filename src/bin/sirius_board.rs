use sirius::{Driver, Net, Signal, Simulator};
use std::error::Error;
use std::fs;
use std::io::{self, BufRead, Write};
use std::time::Instant;

type Result<T> = std::result::Result<T, Box<dyn Error>>;

fn number<T: std::str::FromStr>(words: &mut std::str::SplitWhitespace<'_>) -> Result<T> {
    words
        .next()
        .and_then(|s| s.parse().ok())
        .ok_or_else(|| "invalid model or stimulus field".into())
}

fn model(path: &str) -> Result<(Simulator, Vec<Vec<Signal>>)> {
    let source = fs::read_to_string(path)?;
    let mut lines = source.lines();
    let ports = [16, 5, 16, 7, 4]
        .into_iter()
        .map(|width| {
            let mut words = lines.next().ok_or("missing port")?.split_whitespace();
            let bits = (0..width)
                .map(|_| number(&mut words))
                .collect::<Result<Vec<_>>>()?;
            if words.next().is_some() {
                return Err("invalid port width".into());
            }
            Ok(bits)
        })
        .collect::<Result<Vec<_>>>()?;
    let mut nets = Vec::new();
    for line in lines {
        let mut words = line.split_whitespace();
        let driver = match words.next() {
            Some("in") => Driver::Input,
            Some("const") => Driver::Constant(number(&mut words)?),
            Some("not") => Driver::Not(number(&mut words)?),
            Some("and") => Driver::And(number(&mut words)?, number(&mut words)?),
            Some("or") => Driver::Or(number(&mut words)?, number(&mut words)?),
            Some("xor") => Driver::Xor(number(&mut words)?, number(&mut words)?),
            Some("mux") => Driver::Select {
                condition: number(&mut words)?,
                high: number(&mut words)?,
                low: number(&mut words)?,
            },
            Some("dff") => Driver::Register {
                next: number(&mut words)?,
                initial: number(&mut words)?,
            },
            _ => return Err("unsupported model operation".into()),
        };
        if words.next().is_some() {
            return Err("unexpected model field".into());
        }
        nets.push(Net { width: 1, driver });
    }
    if ports.iter().flatten().any(|&id| id >= nets.len()) {
        return Err("invalid board port".into());
    }
    Ok((Simulator::new(nets)?, ports))
}

fn read_bus(sim: &Simulator, bits: &[Signal]) -> u64 {
    bits.iter()
        .enumerate()
        .fold(0, |value, (i, &bit)| value | (sim.read(bit).unwrap() << i))
}

fn main() -> Result<()> {
    let path = std::env::args().nth(1).ok_or("missing board model path")?;
    let (mut sim, ports) = model(&path)?;
    let mut digits = [127; 4];
    let mut last_seen = [0; 4];
    let mut previous = (16, 128);
    let mut inputs = Vec::with_capacity(21);
    let mut output = io::stdout().lock();
    for line in io::stdin().lock().lines() {
        let line = line?;
        let mut words = line.split_whitespace();
        let switches: u64 = number(&mut words)?;
        let buttons: u64 = number(&mut words)?;
        let count: u32 = number(&mut words)?;
        if switches > 65535
            || buttons > 31
            || !(1..=16_000_000).contains(&count)
            || words.next().is_some()
        {
            return Err("stimulus out of range".into());
        }
        let started = Instant::now();
        inputs.clear();
        for (bits, value) in [(&ports[0], switches), (&ports[1], buttons)] {
            inputs.extend(
                bits.iter()
                    .enumerate()
                    .map(|(i, &id)| (id, (value >> i) & 1)),
            );
        }
        sim.set_inputs(&inputs)?;
        for i in 0..count {
            sim.tick()?;
            let scan = (read_bus(&sim, &ports[4]), read_bus(&sim, &ports[3]));
            if i % 64 == 0 || scan != previous {
                previous = scan;
                for digit in 0..4 {
                    if scan.0 & (1 << digit) == 0 {
                        digits[digit] = scan.1;
                        last_seen[digit] = sim.cycle();
                    }
                }
            }
        }
        for digit in 0..4 {
            if sim.cycle() - last_seen[digit] > 1_000_000 {
                digits[digit] = 127;
            }
        }
        let leds = read_bus(&sim, &ports[2]);
        writeln!(
            output,
            "{}|{}|{},{},{},{}|{}",
            sim.cycle(),
            leds,
            digits[0],
            digits[1],
            digits[2],
            digits[3],
            started.elapsed().as_micros()
        )?;
        output.flush()?;
    }
    Ok(())
}
