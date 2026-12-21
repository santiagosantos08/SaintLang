extern "C" library("c") {
    fn abs(x: i32) -> i32
    fn strlen(s: raw_ptr<u8>) -> u64
}

@export_c
fn saint_double_cb(x: i32) -> i32 {
    return x * 2
}

fn main() {
    var v: i32 = -42
    var p: raw_ptr<i32> = &v
    unsafe {
        let deref_v = *p
        let a = abs(deref_v)
        print(a)

        let msg = "SaintLang"
        let n = strlen(msg.as_cstr())
        print(n)
    }
    print(saint_double_cb(21))
}
