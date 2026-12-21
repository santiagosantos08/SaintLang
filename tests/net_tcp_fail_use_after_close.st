fn main() -> Result<void, string> {
    var srv = TcpListener::bind("127.0.0.1:19877")?
    var client = TcpStream::connect("127.0.0.1:19877")?
    client.close()
    // Compile error: TcpStream<Connected> consumed by close()!
    let _w = client.write("should fail")?
    srv.close()
    return Ok()
}
