fn swap(inout a: int, inout b: int) {
    let tmp = a
    a = b
    b = tmp
}

fn main() {
    var a = 10
    swap(inout a, inout a)
}
