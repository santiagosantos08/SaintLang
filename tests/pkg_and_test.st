fn square(x: int) -> int {
    return x * x
}

@test
fn test_square_positive() {
    if square(5) != 25 {
        print("FAIL")
    }
}

@test
fn test_square_zero() {
    if square(0) != 0 {
        print("FAIL")
    }
}

fn main() {
    print(square(4))
}
