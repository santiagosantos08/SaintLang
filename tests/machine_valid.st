machine Connection {
    Disconnected,
    Connecting { attempt: int },
    Connected { session_id: int },
    transitions {
        Disconnected -> Connecting,
        Connecting -> Connected,
        Connected -> Disconnected,
    }
}

fn describe(c: Connection) {
    match c {
        Connection::Disconnected => print("disconnected"),
        Connection::Connecting { attempt } => print(attempt),
        Connection::Connected { session_id } => print(session_id),
    }
}

fn main() {
    var conn = Connection::Disconnected
    describe(conn)
    conn = Connection::Connecting { attempt: 1 }
    describe(conn)
    conn = Connection::Connected { session_id: 777 }
    describe(conn)
    conn = Connection::Disconnected
    describe(conn)
}
