fn compute_a() -> int {
    return 11
}

fn compute_b() -> int {
    return 22
}

fn main() {
    var a: Option<int> = bg compute_a()
    var b: Option<int> = bg compute_b()

    var a_runs = 0
    var b_runs = 0
    var done_a = false
    var done_b = false

    while !(done_a && done_b) {
        sync_wait
        react {
            match a {
                Some(v) => {
                    a_runs += 1
                    done_a = true
                    let msg = "a ready" + "!"
                    print(msg)
                    print(v)
                }
                None => {}
            }
            match b {
                Some(v) => {
                    b_runs += 1
                    done_b = true
                    let msg = "b ready" + "!"
                    print(msg)
                    print(v)
                }
                None => {}
            }
        }
    }

    // Verify each reactive branch ran exactly once (only when its bound variable swapped)!
    print(a_runs)
    print(b_runs)
}
