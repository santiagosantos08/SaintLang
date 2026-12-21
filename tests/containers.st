fn main() {
    // Map<string, int>
    var scores: Map<string, int> = Map::new()
    scores.insert("alice", 95)
    scores.insert("bob", 80)
    match scores.get("alice") {
        Some(v) => print(v),
        None => print("missing"),
    }

    // SlotMap<string> + stale handle returns None
    var sm: SlotMap<string> = SlotMap::new()
    let h1 = sm.insert("entity_a")
    let h2 = sm.insert("entity_b")
    sm.remove(h1)
    match sm.get(h1) {
        Some(v) => print(v),
        None => print("stale_none"),
    }
    match sm.get(h2) {
        Some(v) => print(v),
        None => print("missing"),
    }

    // Graph<string, int> + stale handle returns None
    var g: Graph<string, int> = Graph::new()
    let n1 = g.add_node("A")
    let n2 = g.add_node("B")
    let _e = g.add_edge(n1, n2, 10)
    let nb = g.neighbors(n1)
    print(nb.len())
    g.remove_node(n2)
    match g.get(n2) {
        Some(v) => print(v),
        None => print("graph_stale_none"),
    }

    // Tree<string>
    var tr: Tree<string> = Tree::new()
    let root = tr.add_root("root")
    let child = tr.add_child(root, "child1")
    let kids = tr.children(root)
    print(kids.len())
    match tr.get(child) {
        Some(v) => print(v),
        None => print("missing"),
    }

    // LinkedList<int>
    var ll: LinkedList<int> = LinkedList::new()
    let _a = ll.push_back(10)
    let _b = ll.push_back(20)
    let _c = ll.push_front(5)
    print(ll.len())
    match ll.pop_front() {
        Some(v) => print(v),
        None => print("empty"),
    }

    // Lock-free RingBuffer<int, 4>
    var rb: RingBuffer<int, 4> = RingBuffer::new()
    rb.push(100)
    rb.push(200)
    print(rb.len())
    match rb.pop() {
        Some(v) => print(v),
        None => print("empty"),
    }
}
