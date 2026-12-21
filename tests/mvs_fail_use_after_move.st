fn consume(move xs: List<string>) {
    print(xs.len())
}

fn main() {
    var items: List<string> = ["alpha", "beta"]
    consume(move items)
    print(items.len())
}
