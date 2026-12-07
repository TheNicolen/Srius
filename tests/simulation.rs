use sirius::{Driver::*, Error, Net, Simulator};

fn net(width: u8, driver: sirius::Driver) -> Net {
    Net { width, driver }
}

#[test]
fn half_adder_evaluates_all_inputs_in_dependency_order() {
    let mut sim = Simulator::new(vec![
        net(1, Copy(4)),
        net(1, Input),
        net(1, Input),
        net(1, And(1, 2)),
        net(1, Xor(1, 2)),
    ])
    .unwrap();
    for a in 0..=1 {
        for b in 0..=1 {
            sim.set_inputs(&[(1, a), (2, b)]).unwrap();
            assert_eq!(sim.read(0), Some((a + b) % 2));
            assert_eq!(sim.read(3), Some((a + b) / 2));
        }
    }
    assert_eq!(sim.cycle(), 0);
}

#[test]
fn simultaneous_register_updates_preserve_previous_values() {
    let mut sim = Simulator::new(vec![
        net(
            1,
            Register {
                next: 1,
                initial: 0,
            },
        ),
        net(
            1,
            Register {
                next: 0,
                initial: 1,
            },
        ),
    ])
    .unwrap();
    sim.tick().unwrap();
    assert_eq!((sim.read(0), sim.read(1)), (Some(1), Some(0)));
    sim.tick().unwrap();
    assert_eq!((sim.read(0), sim.read(1)), (Some(0), Some(1)));
    assert_eq!(sim.cycle(), 2);
}

#[test]
fn counter_wraps_and_replays_deterministically() {
    let circuit = vec![
        net(
            4,
            Register {
                next: 5,
                initial: 14,
            },
        ),
        net(1, Input),
        net(4, Constant(1)),
        net(4, Add(0, 2)),
        net(1, Equal(0, 2)),
        net(
            4,
            Select {
                condition: 1,
                high: 3,
                low: 0,
            },
        ),
    ];
    for _ in 0..2 {
        let mut sim = Simulator::new(circuit.clone()).unwrap();
        for (enabled, result) in [(1, 15), (1, 0), (0, 0), (1, 1)] {
            sim.set_inputs(&[(1, enabled)]).unwrap();
            sim.tick().unwrap();
            assert_eq!(sim.read(0), Some(result));
            assert_eq!(sim.read(4), Some(u64::from(result == 1)));
        }
    }
}

#[test]
fn invalid_models_and_batches_are_rejected() {
    assert!(matches!(
        Simulator::new(vec![net(1, Not(0))]),
        Err(Error::CombinationalCycle)
    ));
    assert!(matches!(
        Simulator::new(vec![net(1, Copy(1))]),
        Err(Error::InvalidReference { net: 0, source: 1 })
    ));
    assert!(matches!(
        Simulator::new(vec![net(1, Copy(1)), net(2, Input)]),
        Err(Error::WidthMismatch(0))
    ));
    let mut sim = Simulator::new(vec![net(1, Input), net(1, Input)]).unwrap();
    assert_eq!(
        sim.set_inputs(&[(0, 1), (1, 2)]),
        Err(Error::ValueOutOfRange(1))
    );
    assert_eq!(sim.read(0), Some(0));
}
