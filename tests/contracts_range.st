comptime assert(2 + 2 == 4)

fn set_volume(v: int<0..100>) -> int requires(v >= 0) {
    return v
}

fn main() {
    comptime assert(10 * 10 == 100)
    let ok_val: int<0..100> = 75
    print(set_volume(ok_val))

    var dynamic_val = 42
    @runtime_check
    let checked: int<0..100> = dynamic_val
    print(checked)
}
