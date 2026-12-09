import Foundation

/// 「接続する」を押したときの進み方。
/// 保存済みの識別子があれば直接接続を試み、無ければ
/// 選択式スキャン（一覧から本人が選ぶ）へ進む。
enum ConnectionPlan: Equatable {
    case direct(UUID)
    case selection
}

/// 本体と判定できた端末の識別子（CBPeripheral.identifier）の保存。
///
/// 本体の広告に入っているのは名前だけで、サービス UUID では
/// 絞れない。名前も将来変わる前提のため、判定は接続後の
/// サービス確認で行い、確認できた端末の識別子だけをここへ
/// 残す。次回以降は識別子で端末を取り戻して直接接続する。
enum SavedDeviceStore {
    static let defaultsKey = "savedPeripheralIdentifier"

    static func load(from defaults: UserDefaults = .standard) -> UUID? {
        guard let text = defaults.string(forKey: defaultsKey) else {
            return nil
        }
        return UUID(uuidString: text)
    }

    static func save(_ identifier: UUID,
                     to defaults: UserDefaults = .standard) {
        defaults.set(identifier.uuidString, forKey: defaultsKey)
    }

    static func clear(from defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: defaultsKey)
    }

    /// 保存済みの識別子の有無から、接続の進み方を決める。
    static func plan(savedIdentifier: UUID?) -> ConnectionPlan {
        if let savedIdentifier {
            return .direct(savedIdentifier)
        }
        return .selection
    }
}
