fn main() -> Result<void, string> {
    var rb: RingBuffer<f32, 256> = RingBuffer::new()
    var stream = AudioStream::start_headless(inout rb)?

    var i = 0
    while i < 64 {
        rb.push(0.25)
        i += 1
    }

    // Stop consumes AudioStream<Running> and drains remaining frames cleanly
    stream.stop()
    print("audio_ok")
    return Ok()
}
