fn secret_offset() -> int {
    return 100
}

pub fn add_with_offset(x: int) -> int {
    return x + secret_offset()
}

pub fn unused_exported() -> int {
    return 9999
}
