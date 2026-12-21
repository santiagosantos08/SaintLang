enum Color {
    @default
    Red,
    Green,
    Blue(int),
}

fn describe(c: Color) {
    match c {
        Color::Red => print("red"),
        Color::Green => print("green"),
        Color::Blue(val) => print(val),
    }
}

fn main() {
    let c1 = Color::default()
    let c2 = Color::Green
    let c3 = Color::Blue(42)
    describe(c1)
    describe(c2)
    describe(c3)
}
