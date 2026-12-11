import Foundation

/// PixSmart 纯图像 EIS 封装：眼镜导入照片后做防抖。
/// 模拟器 / 鉴权失败 / 处理失败时原样返回，不阻断导入。
enum PixSmartEIS {
    /// 有公网时调用一次完成设备激活（避免连眼镜热点后出现 -21）。
    @discardableResult
    static func prewarmLicense(serialNumber: String?) -> Bool {
        guard let serialNumber else { return false }
        let ok = PixSmartImageStabilizer.prewarmLicense(forSerialNumber: serialNumber)
        print("[PixSmartEIS] prewarmLicense ok=\(ok)")
        return ok
    }

    /// 对照片数据做 EIS；失败则返回原始 data。
    static func stabilizePhotoData(_ data: Data, serialNumber: String?, quality: CGFloat = 0.92) -> Data {
        guard let serialNumber else { return data }
        do {
            let stabilized = try PixSmartImageStabilizer.stabilizeImageData(
                data,
                compressionQuality: quality,
                serialNumber: serialNumber,
                error: nil
            )
            return stabilized
        } catch {
            print("[PixSmartEIS] skip: \(error.localizedDescription)")
            return data
        }
    }
}
