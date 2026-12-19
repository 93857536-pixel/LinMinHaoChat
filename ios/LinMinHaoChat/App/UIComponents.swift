import SwiftUI

// MARK: - 统一输入框外观
// 全站输入框共用:卡片式背景 + 细描边(深色模式也清晰可见),
// 替代原生 .roundedBorder 灰描边与 systemGray6 浅灰块。
//
// ⚠️ 2026-12-19 用户反馈「每个输入地方都没有一个框来提示用户」:
//   旧 lmhInput() 只给了 secondarySystemGroupedBackground 底色 — 在 Form/List 里
//   行背景本身就是这个色,等于完全隐形;而 Form 里的裸 TextField 更是只有占位文字。
//   现在统一:浅填充(tertiarySystemFill) + hairline 描边(separator 0.7),Form 内用 lmhFieldBox()。

extension View {
    /// 表单输入框统一样式(卡片背景 + 圆角 + 可见描边,深色友好)
    func lmhInput() -> some View {
        self
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.6)
            )
    }

    /// Form / List 行内输入框:浅填充 + 描边,让用户一眼看出这里是可输入区域
    func lmhFieldBox() -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.6)
            )
    }

    /// 聊天输入栏气泡样式(圆角胶囊,与表单卡片同底色 + 细描边)
    func lmhChatInputBubble() -> some View {
        self
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 38)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.6)
            )
    }
}
