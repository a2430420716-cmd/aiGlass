import Foundation

/// Returning home follows the live bound connection. The visible page keeps
/// its identity while a user-selected connection is being established.
enum HomeDeviceSelection {
    /// Keep the page being browsed separate from the BLE connection target.
    /// The trailing add-device page is a real destination, including after refreshes.
    static func visibleIndex(browsedKey: String?, connectionIndex: Int, cardKeys: [String]) -> Int {
        if let browsedKey,
           let index = cardKeys.firstIndex(where: {
               $0.caseInsensitiveCompare(browsedKey) == .orderedSame
           }) {
            return index
        }
        return cardKeys.indices.contains(connectionIndex) ? connectionIndex : 0
    }

    /// Promote the live device without changing the relative order of other cards.
    static func connectedFirst<Card>(_ cards: [Card], isConnected: (Card) -> Bool) -> [Card] {
        guard let index = cards.firstIndex(where: isConnected), index > 0 else { return cards }
        var ordered = cards
        let connected = ordered.remove(at: index)
        ordered.insert(connected, at: 0)
        return ordered
    }

    static func canManageConnection(homeIsVisible: Bool, pairingInProgress: Bool,
                                    hasPresentedPage: Bool) -> Bool {
        homeIsVisible && !pairingInProgress && !hasPresentedPage
    }

    static func keyOnReturn(selected: String?, connected: String?, bound: [String]) -> String? {
        for candidate in [connected, selected].compactMap({ $0 }) {
            if let key = bound.first(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                return key
            }
        }
        return bound.first
    }
}

/// Scroll layout callbacks are not user selections. In particular, the first
/// visible index must not replace the connected device when home is recreated.
struct HomeCarouselSelection {
    private(set) var index: Int?
    private var acceptsUserUpdates = false
    private var cardOrder: [String] = []
    private var pendingUserIndex: Int?

    mutating func synchronize(to index: Int, cardOrder: [String]) {
        self.index = index
        self.cardOrder = cardOrder
        acceptsUserUpdates = false
        pendingUserIndex = nil
    }

    mutating func beginUserScroll() { acceptsUserUpdates = true }

    mutating func receiveVisibleIndex(_ index: Int?, cardOrder: [String]) -> Int? {
        // Reject callbacks from a layout reorder, even before onChange synchronizes it.
        guard acceptsUserUpdates, self.cardOrder == cardOrder,
              let index, cardOrder.indices.contains(index) else { return nil }
        self.index = index
        pendingUserIndex = index
        return index
    }

    func pendingSelection(cardOrder: [String]) -> Int? {
        guard self.cardOrder == cardOrder else { return nil }
        return pendingUserIndex
    }

    mutating func finishUserScroll() {
        acceptsUserUpdates = false
        pendingUserIndex = nil
    }
}
