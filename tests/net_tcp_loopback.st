fn main() -> Result<void, string> {
    var listener = TcpListener::bind("127.0.0.1:0")?
    let p = listener.port()
    print(p > 0)

    // Bind a known ephemeral port test: connect via a second listener on 127.0.0.1:19876
    listener.close()

    var srv = TcpListener::bind("127.0.0.1:19876")?
    var client = TcpStream::connect("127.0.0.1:19876")?
    var server_conn = srv.accept()?

    let _w = client.write("ping-saint")?
    client.close()

    let received = server_conn.read()?
    print(received)
    server_conn.close()
    srv.close()
    return Ok()
}
