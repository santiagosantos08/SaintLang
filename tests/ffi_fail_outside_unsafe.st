fn main() {
    var x: int = 10
    let p: raw_ptr<int> = &x
    // Compile error: dereferencing raw_ptr outside unsafe block!
    let y = *p
    print(y)
}
