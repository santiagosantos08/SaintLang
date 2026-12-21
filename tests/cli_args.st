@cli(name: "saint-demo", version: "1.2.3")
struct CliArgs {
    @arg(short: 'o', long: "output")
    output: string = "default.out"

    @arg(short: 'n', long: "count")
    count: int = 3

    @arg(positional)
    input: string = "stdin"
}

fn main() {
    let args = CliArgs::parse()
    print(args.output)
    print(args.count)
    print(args.input)
}
