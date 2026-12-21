struct Totals {
    sum: int
}

fn main() {
    var items: List<int> = [1, 2, 3, 4, 5, 6, 7, 8]
    var counter = 0

    parallel for inout x in items {
        x = x * 2
        counter += x
    }

    print(counter)

    var totals = Totals { sum: 0 }
    @warn_lock
    parallel for inout x in items {
        totals.sum += x
    }
    print(totals.sum)
}
