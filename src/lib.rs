use std::collections::VecDeque;
use std::fmt;

pub type Signal = usize;

#[derive(Clone, Copy, Debug)]
pub enum Driver {
    Input,
    Constant(u64),
    Copy(Signal),
    Not(Signal),
    And(Signal, Signal),
    Or(Signal, Signal),
    Xor(Signal, Signal),
    Add(Signal, Signal),
    Equal(Signal, Signal),
    Select {
        condition: Signal,
        high: Signal,
        low: Signal,
    },
    Register {
        next: Signal,
        initial: u64,
    },
}

#[derive(Clone, Copy, Debug)]
pub struct Net {
    pub width: u8,
    pub driver: Driver,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    InvalidWidth(Signal),
    InvalidReference { net: Signal, source: Signal },
    WidthMismatch(Signal),
    ValueOutOfRange(Signal),
    CombinationalCycle,
    InvalidInput(Signal),
    CycleLimit,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for Error {}

pub struct Simulator {
    nets: Vec<Net>,
    masks: Vec<u64>,
    schedule: Vec<Signal>,
    registers: Vec<(Signal, Signal)>,
    values: Vec<u64>,
    pending: Vec<u64>,
    cycle: u64,
}

impl Simulator {
    pub fn new(nets: Vec<Net>) -> Result<Self, Error> {
        let masks: Vec<_> = nets
            .iter()
            .enumerate()
            .map(|(id, net)| {
                if !(1..=64).contains(&net.width) {
                    return Err(Error::InvalidWidth(id));
                }
                Ok(u64::MAX >> (64 - net.width))
            })
            .collect::<Result<_, _>>()?;

        let mut users = vec![Vec::new(); nets.len()];
        let mut incoming = vec![0; nets.len()];
        let mut registers = Vec::new();
        let mut values = vec![0; nets.len()];
        for (id, net) in nets.iter().enumerate() {
            let width = |source| {
                nets.get(source)
                    .map(|n: &Net| n.width)
                    .ok_or(Error::InvalidReference { net: id, source })
            };
            let same_width = |source| {
                if width(source)? == net.width {
                    Ok(())
                } else {
                    Err(Error::WidthMismatch(id))
                }
            };
            let one_bit = |source| {
                if width(source)? == 1 {
                    Ok(())
                } else {
                    Err(Error::WidthMismatch(id))
                }
            };
            let mut depend_on = |source: Signal| {
                users[source].push(id);
                incoming[id] += 1;
            };
            match net.driver {
                Driver::Input => {}
                Driver::Constant(value) | Driver::Register { initial: value, .. } => {
                    if value > masks[id] {
                        return Err(Error::ValueOutOfRange(id));
                    }
                    values[id] = value;
                    if let Driver::Register { next, .. } = net.driver {
                        same_width(next)?;
                        registers.push((id, next));
                    }
                }
                Driver::Copy(a) | Driver::Not(a) => {
                    same_width(a)?;
                    depend_on(a);
                }
                Driver::And(a, b) | Driver::Or(a, b) | Driver::Xor(a, b) | Driver::Add(a, b) => {
                    same_width(a)?;
                    same_width(b)?;
                    depend_on(a);
                    depend_on(b);
                }
                Driver::Equal(a, b) => {
                    if net.width != 1 || width(a)? != width(b)? {
                        return Err(Error::WidthMismatch(id));
                    }
                    depend_on(a);
                    depend_on(b);
                }
                Driver::Select {
                    condition,
                    high,
                    low,
                } => {
                    one_bit(condition)?;
                    same_width(high)?;
                    same_width(low)?;
                    depend_on(condition);
                    depend_on(high);
                    depend_on(low);
                }
            }
        }

        let mut ready: VecDeque<_> = (0..nets.len()).filter(|&id| incoming[id] == 0).collect();
        let mut schedule = Vec::new();
        let mut visited = 0;
        while let Some(id) = ready.pop_front() {
            visited += 1;
            if !matches!(
                nets[id].driver,
                Driver::Input | Driver::Constant(_) | Driver::Register { .. }
            ) {
                schedule.push(id);
            }
            for &user in &users[id] {
                incoming[user] -= 1;
                if incoming[user] == 0 {
                    ready.push_back(user);
                }
            }
        }
        if visited != nets.len() {
            return Err(Error::CombinationalCycle);
        }

        let pending = vec![0; registers.len()];
        let mut sim = Self {
            nets,
            masks,
            schedule,
            registers,
            values,
            pending,
            cycle: 0,
        };
        sim.settle();
        Ok(sim)
    }

    pub fn cycle(&self) -> u64 {
        self.cycle
    }

    pub fn read(&self, signal: Signal) -> Option<u64> {
        self.values.get(signal).copied()
    }

    /// Apply a batch before the next rising edge. Invalid batches leave all signals unchanged.
    /// If a signal appears more than once, its last value wins.
    pub fn set_inputs(&mut self, inputs: &[(Signal, u64)]) -> Result<(), Error> {
        for &(id, value) in inputs {
            if !matches!(self.nets.get(id).map(|net| net.driver), Some(Driver::Input)) {
                return Err(Error::InvalidInput(id));
            }
            if value > self.masks[id] {
                return Err(Error::ValueOutOfRange(id));
            }
        }
        for &(id, value) in inputs {
            self.values[id] = value;
        }
        self.settle();
        Ok(())
    }

    /// Advance one rising edge of the shared clock.
    pub fn tick(&mut self) -> Result<(), Error> {
        let next_cycle = self.cycle.checked_add(1).ok_or(Error::CycleLimit)?;
        for (pending, &(_, next)) in self.pending.iter_mut().zip(&self.registers) {
            *pending = self.values[next];
        }
        for (&(id, _), &pending) in self.registers.iter().zip(&self.pending) {
            self.values[id] = pending;
        }
        self.cycle = next_cycle;
        self.settle();
        Ok(())
    }

    fn settle(&mut self) {
        for &id in &self.schedule {
            let v = &self.values;
            let value = match self.nets[id].driver {
                Driver::Copy(a) => v[a],
                Driver::Not(a) => !v[a],
                Driver::And(a, b) => v[a] & v[b],
                Driver::Or(a, b) => v[a] | v[b],
                Driver::Xor(a, b) => v[a] ^ v[b],
                Driver::Add(a, b) => v[a].wrapping_add(v[b]),
                Driver::Equal(a, b) => u64::from(v[a] == v[b]),
                Driver::Select {
                    condition,
                    high,
                    low,
                } => {
                    if v[condition] == 1 {
                        v[high]
                    } else {
                        v[low]
                    }
                }
                _ => unreachable!("only combinational nets are scheduled"),
            };
            self.values[id] = value & self.masks[id];
        }
    }
}
