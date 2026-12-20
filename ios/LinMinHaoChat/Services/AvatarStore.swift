import SwiftUI
import UIKit

/// 用户头像:上传(相册选图 → 压到 512 方图、剔除 EXIF → POST /avatars)+ 拉取缓存。
///
/// 缓存策略:
/// - 正缓存:NSCache 存 UIImage(内存紧张自动释放)
/// - 负缓存:服务端返回 404(没有头像/无权查看)时不反复请求
/// - 换头像后本人这份立即写回缓存(无需等下次网络)
@MainActor
final class AvatarStore: ObservableObject {
    static let shared = AvatarStore()

    private let cache = NSCache<NSString, UIImage>()
    private var noAvatar: Set<Int> = []
    private var inflight: [Int: Task<AvatarFetch, Never>] = [:]

    /// 单次拉取结果:图 / 确认无头像(404) / 瞬时失败(网络/401等, 不可负缓存)
    private enum AvatarFetch {
        case image(UIImage)
        case notFound
        case failed
    }

    /// 我的头像版本号(上传成功后更新;界面据此刷新)
    @Published private(set) var myAvatarUpdatedAt: Int64?

    private func key(_ userId: Int) -> NSString { "avatar-\(userId)" as NSString }

    /// 同步读缓存(不触发网络)
    func cached(userId: Int) -> UIImage? { cache.object(forKey: key(userId)) }

    /// 异步取头像。hasAvatar == false / 已知无头像时直接走兜底(不打网络)。
    ///
    /// ⚠️ 判断顺序是关键(修复"移除头像后仍显示上一张"的竞态):
    /// 否定事实(hasAvatar==false、noAvatar 负缓存)必须【优先于】NSCache 正缓存。
    /// 否则删除前发起的 in-flight 下载完成时会把旧图写回 NSCache,
    /// 后续取图命中脏缓存顶掉"已删除"的事实,头像就变不回默认了。
    func image(userId: Int, hasAvatar: Bool? = nil) async -> UIImage? {
        if hasAvatar == false { return nil }                        // 1. 调用方明确"无头像" → 兜底
        // 服务端权威事实(hasAvatar == true)优先于负缓存: 否则「A 打开时 B 没头像→写入 noAvatar,
        // 之后 B 上传头像」时 A 永远看不到(旧实现 noAvatar 判定在 hasAvatar==true 之前, invalidate 全仓无调用)。
        if hasAvatar == true { noAvatar.remove(userId) }
        if noAvatar.contains(userId) { return nil }                 // 2. 负缓存优先于正缓存(删了就永不回显旧图)
        if let img = cache.object(forKey: key(userId)) { return img } // 3. 正缓存
        guard userId > 0, AppState.shared.authToken != nil else { return nil }
        if let running = inflight[userId] {
            switch await running.value {
            case .image(let img): return img
            case .notFound:
                // 等待分支漏记负缓存(旧实现只 return nil): 之后每次都会重新发起下载
                noAvatar.insert(userId)
                return nil
            default: return nil
            }
        }
        guard let token = AppState.shared.authToken else { return nil }

        let task = Task<AvatarFetch, Never> {
            do {
                let data = try await AvatarAPI.download(userId: userId, token: token)
                // 下载期间若已删除/标记无头像 → 丢弃这张旧图,绝不回写脏缓存
                if noAvatar.contains(userId) { return .notFound }
                guard let img = UIImage(data: data) else { return .failed }
                return .image(img)
            } catch let e as ApiError {
                // ⚠️ 只有 404 才是「服务端确认没有头像/不可见」;401/5xx/超时不能负缓存,
                // 否则一次瞬时抖动会让这个人的头像整场会话都退回首字(用户看到「头像变成字」)。
                return e.status == 404 ? .notFound : .failed
            } catch {
                return .failed
            }
        }
        inflight[userId] = task
        let result = await task.value
        inflight[userId] = nil
        switch result {
        case .image(let img):
            if noAvatar.contains(userId) { return nil }
            cache.setObject(img, forKey: key(userId))
            return img
        case .notFound:
            noAvatar.insert(userId)
            return nil
        case .failed:
            return nil   // 不写负缓存,下次进入/刷新会重新尝试
        }
    }

    /// 上传/更换我的头像(自动压方图 + 去 EXIF)。返回服务端头像版本号。
    @discardableResult
    func upload(_ image: UIImage) async throws -> Int64 {
        guard let token = AppState.shared.authToken, let uid = AppState.shared.userId else {
            throw ApiError(status: 401, message: "请先登录")
        }
        guard let jpeg = Self.normalizedJPEG(image) else {
            throw ApiError(status: 400, message: "图片处理失败,请换一张")
        }
        let r = try await AvatarAPI.upload(jpeg: jpeg, token: token)
        let version = r.avatarUpdatedAt ?? Int64(Date().timeIntervalSince1970 * 1000)
        // 立即刷新本地缓存与版本号
        if let squared = UIImage(data: jpeg) { cache.setObject(squared, forKey: key(uid)) }
        noAvatar.remove(uid)
        myAvatarUpdatedAt = version
        AppState.shared.applyAvatar(updatedAt: version)
        return version
    }

    /// 删除我的头像
    func removeMyAvatar() async throws {
        guard let token = AppState.shared.authToken, let uid = AppState.shared.userId else { return }
        try await AvatarAPI.delete(token: token)
        cache.removeObject(forKey: key(uid))
        noAvatar.insert(uid)
        myAvatarUpdatedAt = nil
        AppState.shared.applyAvatar(updatedAt: nil)
    }

    /// 让某人的头像缓存失效(换头像后对方刷新时用)
    func invalidate(userId: Int) {
        cache.removeObject(forKey: key(userId))
        noAvatar.remove(userId)
    }

    /// 居中裁方 + 缩放到 maxSide(默认 512),输出 JPEG。
    /// ⚠️ UIGraphicsImageRenderer 重绘天然丢弃原始 EXIF(含 GPS),不把位置信息传上服务器。
    static func normalizedJPEG(_ image: UIImage, maxSide: CGFloat = 512, quality: CGFloat = 0.85) -> Data? {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return nil }
        let target = min(maxSide, max(w, h))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: target, height: target), format: format)
        let squared = renderer.image { _ in
            // cover:等比放大到填满画布,居中裁掉多余部分(draw 会正确处理 imageOrientation)
            let scale = max(target / w, target / h)
            let drawSize = CGSize(width: w * scale, height: h * scale)
            image.draw(in: CGRect(x: (target - drawSize.width) / 2,
                                  y: (target - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
        return squared.jpegData(compressionQuality: quality)
    }
}

/// 圆形头像:有自传头像显示图片,否则回退到「渐变 + 首字母」的 ChatAvatar
struct UserAvatar: View {
    let userId: Int
    /// 显示名(昵称 → 账号 ID),用于兜底首字母与无障碍
    let label: String
    /// 服务端告知是否有头像;nil = 未知(仍尝试拉取)
    var hasAvatar: Bool? = nil
    var isGroup = false
    var size: CGFloat = 44

    @State private var image: UIImage?
    /// 观察头像存储:本人换/移除头像后 myAvatarUpdatedAt(版本号)变化 →
    /// task id 变化 → 立即重取(命中缓存,无网络),不必退出重进
    @ObservedObject private var avatarStore = AvatarStore.shared

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color(.separator).opacity(0.35), lineWidth: 0.5))
            } else {
                ChatAvatar(label: label, isGroup: isGroup, size: size)
            }
        }
        .accessibilityLabel(label)
        .task(id: "\(userId)|\(hasAvatar.map(String.init) ?? "-")|\(avatarStore.myAvatarUpdatedAt ?? 0)") {
            image = await avatarStore.image(userId: userId, hasAvatar: hasAvatar)
        }
    }
}
