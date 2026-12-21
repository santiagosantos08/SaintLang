fn main() -> Result<void, string> {
    File::write_text(".saint-cache/test_input.txt", "hello from file")?
    let file_text = File::read_text(".saint-cache/test_input.txt")?

    let out = cmd("echo", ["ok"]).output()?
    let piped = cmd("echo", ["piped line"]).pipe(cmd("wc", ["-w"])).output()?

    var lines: List<string> = []
    lines.push(file_text.trim())
    lines.push(out.stdout.trim())
    lines.push(piped.stdout.trim())

    for inout item in lines {
        item = "> " + item
    }

    for item in lines {
        print(item)
    }

    return Ok()
}
