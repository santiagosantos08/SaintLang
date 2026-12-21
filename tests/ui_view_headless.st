struct Item {
    id: int
    name: string
}

fn main() {
    var title = "SaintLang UI"
    var items: List<Item> = [
        Item { id: 1, name: "Alpha" },
        Item { id: 2, name: "Beta" },
    ]
    var btn_label = "Submit"

    window("SaintLang Headless", 800, 600) {
        view {
            panel("vertical")
            label(title)
            button(btn_label)
            for item in items key item.id {
                label(item.name)
            }
            @a11y(role: "status", label: "Ready") {
                canvas(120.0, 40.0)
            }
            end_panel()
        }

        // Verify 2-pass layout computed non-zero dimensions
        print(ui_layout_width() > 0.0)
        print(ui_layout_height() > 0.0)

        // Verify Accessibility Tree nodes
        print(a11y_node_count())
        print(a11y_has_node("button", "Submit"))
        print(a11y_has_node("label", "Alpha"))
        print(a11y_has_node("status", "Ready"))

        // Mutate state & sync (resets Frame Scratch Arena in O(1))
        title = "Updated UI"
        sync
    }
}
