/// ライブ表示の発話の一覧。同じidの`.utterance`が再び届いたら（L2・L3で文が替わった時）上書きし、無ければ足す
public enum LiveUtterances {
    /// 届いた発話を、今表示している収録の一覧へ入れてよいか。prefixが違う発話（閉じた収録の遅れたL2の再送が、
    /// 新しい収録の表示へ混ざる）は入れない。どちらかのprefixが無ければ（旧形式・まだ何も表示していない）従来どおり入れる。
    /// 停止の後も、表示が直前の収録のままなら、その収録の再送は入れて上書きする
    public static func accepts(_ utterance: Utterance, displayedPrefix: String?) -> Bool {
        guard let prefix = utterance.prefix, let displayedPrefix else { return true }
        return prefix == displayedPrefix
    }

    /// 並びは`start`昇順で、同じ`start`では先に載っていたものが先
    public static func upsert(_ utterance: Utterance, into list: inout [Utterance]) {
        if let index = list.firstIndex(where: { $0.id == utterance.id }) {
            list[index] = utterance
        } else {
            list.append(utterance)
        }
        // `sort`は安定とは限らないので、元の位置を添えて決める
        list = list.enumerated()
            .sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map(\.element)
    }
}
