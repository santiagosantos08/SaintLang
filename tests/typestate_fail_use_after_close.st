fn main() -> Result<void, string> {
    File::write_text(".saint-cache/ts_test.txt", "hello typestate")?
    var f = File::open(".saint-cache/ts_test.txt")?
    f.close()
    // Compile error: use of closed File<Open> after consuming f.close()!
    let text = f.read_text()?
    print(text)
    return Ok()
}
