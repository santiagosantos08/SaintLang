machine Connection {
    Disconnected,
    Connecting { attempt: int },
    Connected { session_id: int },
    transitions {
        Disconnected -> Connecting,
        Connecting -> Connected,
    }
}

fn main() {
    var conn = Connection::Disconnected
    // Illegal direct transition: Disconnected -> Connected is not allowed!
    conn = Connection::Connected { session_id: 1 }
}
