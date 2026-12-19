import SwiftUI
import UIKit

/// 键盘上方「关闭键盘」工具栏(2026-12-19 用户反馈: 点输入框弹出键盘后关不掉)。
/// 数字键盘/邮箱键盘没有回车键, 这个按钮点一下即收起键盘。
/// 用法: 挂在 NavigationStack 内的页面内容上(sheet 里的页面需自带 NavigationStack)。
extension View {
    func lmhKeyboardCloseBar() -> some View {
        self.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("关闭键盘") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                }
                .font(.callout)
                .accessibilityIdentifier("lmh.closeKeyboard")
            }
        }
    }
}
