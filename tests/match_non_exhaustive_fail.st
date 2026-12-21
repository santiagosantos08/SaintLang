enum Color {
    Red,
    Green,
    Blue,
}

fn main() {
    let c = Color::Red
    match c {
        Color::Red => print("red"),
        Color::Green => print("green"),
    }
}
