import SwiftUI

/// 眼镜「关于设备」页：展示 BLE `getdevinfo` 可读字段及账号绑定信息。
struct DeviceAboutView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var authSession: AuthSession
    @ObservedObject private var ble: AstraA1BleManager
    private let boundSerialNumber: String?

    init(ble: AstraA1BleManager, boundSerialNumber: String? = nil) {
        _ble = ObservedObject(wrappedValue: ble)
        self.boundSerialNumber = boundSerialNumber
    }

    private var boundDevice: UserDevice? {
        if let target = normalized(boundSerialNumber) {
            return authSession.userInfo?.device.first {
                normalized($0.serialNumber) == target
            }
        }
        return authSession.userInfo?.device.first
    }

    private var glassImageName: String {
        guard let boundDevice else { return "glass2" }
        let model = GlassDeviceModel(modelName: boundDevice.modelName ?? "", deviceType: boundDevice.deviceType)
        return model.connectedImageName
    }

    private var isAboutDeviceAvailable: Bool {
        guard let boundDevice else { return false }
        return ble.isDeviceAvailable && ble.matchesCurrentDevice(
            serialNumber: boundDevice.serialNumber,
            hardwareSN: boundDevice.hardwareSN
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar

            ScrollView(showsIndicators: false) {
                VStack(spacing: 16) {
                    Image(glassImageName)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 280, maxHeight: 120)
                        .padding(.top, 8)
                        .padding(.bottom, 4)

                    identityCard
                    systemCard
                    storageCard
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
        }
        .background(AppTheme.background.ignoresSafeArea())
        .navigationBarHidden(true)
        .suppressTabBarOnAppear()
        .onAppear {
            ble.ensureConnected(reason: "aboutDevice")
            refreshDeviceInfo()
        }
        .onChangeCompat(of: isAboutDeviceAvailable) { available in
            if available {
                refreshDeviceInfo()
            }
        }
    }

    private var navigationBar: some View {
        ZStack {
            Text(L10n.t("关于设备", "About device"))
                .font(AppTheme.notoSansSC(size: 18, weight: .bold))
                .foregroundStyle(AppTheme.primaryText)

            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(AppTheme.primaryText)
                        .frame(width: 44, height: 44, alignment: .leading)
                }

                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    private var identityCard: some View {
        AboutInfoCard {
            DeviceAboutRow(
                title: L10n.t("设备名称", "Device name"),
                value: displayName,
                showsChevron: false
            )
            AboutCardDivider()
            DeviceAboutRow(title: L10n.t("设备型号", "Model"), value: displayHardwareModel)
            AboutCardDivider()
            DeviceAboutRow(title: L10n.t("序列号", "Serial number"), value: displaySerialNumber)
            AboutCardDivider()
            DeviceAboutRow(title: L10n.t("眼镜MAC地址", "Glasses MAC address"), value: displayMACAddress)
        }
    }

    private var systemCard: some View {
        AboutInfoCard {
            DeviceAboutRow(title: L10n.t("系统名称", "System name"), value: displaySystemName)
            AboutCardDivider()
            DeviceAboutRow(title: L10n.t("蓝牙版本", "Bluetooth version"), value: displayBluetoothVersion)
            AboutCardDivider()
            DeviceAboutRow(title: L10n.t("固件版本", "Firmware version"), value: displayFirmwareVersion)
        }
    }

    private var storageCard: some View {
        AboutInfoCard {
            DeviceAboutRow(title: L10n.t("存储空间", "Storage"), value: displayStorage)
        }
    }

    // MARK: - Display values

    private var displayName: String {
        nonEmpty(boundDevice?.deviceName)
            ?? (isAboutDeviceAvailable ? nonEmpty(ble.deviceName) : nil)
            ?? (isAboutDeviceAvailable ? nonEmpty(ble.currentPeripheralName) : nil)
            ?? nonEmpty(boundDevice?.displayName)
            ?? placeholder
    }

    /// BLE `model` 为硬件型号（如 MCA010）；API `model_name` 为销售型号（如 G5T71）。
    private var displayHardwareModel: String {
        isAboutDeviceAvailable ? (nonEmpty(ble.deviceModel) ?? placeholder) : placeholder
    }

    private var displaySerialNumber: String {
        DeviceIdentityPresentation.hardwareSN(
            candidates: [
                isAboutDeviceAvailable ? ble.deviceSN : nil,
                (boundDevice?.serialNumber).flatMap { ble.cachedHardwareSN(forSerialNumber: $0) },
                boundDevice?.hardwareSN
            ],
            bluetoothID: boundDevice?.serialNumber
        ) ?? placeholder
    }

    /// 一代眼镜通过 0x21 回传真实 BLE MAC，二代通过 getdevinfo type 8
    /// 回传真实 BLE MAC。iOS CoreBluetooth UUID 不能作为眼镜 MAC 展示。
    private var displayMACAddress: String {
        if isAboutDeviceAvailable, let address = nonEmpty(ble.deviceHardwareAddress) {
            return address
        }
        if ble.deviceGeneration == .gen2 {
            return placeholder
        }
        return nonEmpty(boundDevice?.serialNumber) ?? placeholder
    }

    /// 协议未提供系统名称字段；MOCO 眼镜固件系统名为 MOS。
    private var displaySystemName: String {
        isAboutDeviceAvailable ? "MOS" : placeholder
    }

    private var displayBluetoothVersion: String {
        guard isAboutDeviceAvailable else { return placeholder }
        if ble.isQueryingAboutDeviceInfo, ble.deviceVersion2800 == nil {
            return L10n.t("加载中...", "Loading…")
        }
        return nonEmpty(ble.deviceVersion2800) ?? placeholder
    }

    private var displayFirmwareVersion: String {
        guard isAboutDeviceAvailable else { return placeholder }
        if ble.isQueryingAboutDeviceInfo, ble.deviceVersion6350 == nil {
            return L10n.t("加载中...", "Loading…")
        }
        return nonEmpty(ble.deviceVersion6350) ?? placeholder
    }

    private var displayStorage: String {
        guard isAboutDeviceAvailable else { return placeholder }
        if ble.isQueryingAboutDeviceInfo, ble.deviceStorage == nil {
            return L10n.t("加载中...", "Loading…")
        }
        if ble.deviceStorage != nil {
            let separator = L10n.usesEnglish ? " " : ""
            return L10n.t("已使用", "Used") + separator + ble.deviceStorageDisplay
        }
        return placeholder
    }

    private var placeholder: String { "—" }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private func normalized(_ value: String?) -> String? {
        nonEmpty(value)?.lowercased()
    }

    private func refreshDeviceInfo() {
        if isAboutDeviceAvailable {
            ble.queryAboutDeviceInfo()
        }
    }
}

private struct AboutInfoCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 16)
        .background(AppTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

private struct AboutCardDivider: View {
    var body: some View {
        Divider()
            .overlay(Color(red: 0.94, green: 0.94, blue: 0.94))
    }
}

private struct DeviceAboutRow: View {
    let title: String
    let value: String
    var showsChevron: Bool = false

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(AppTheme.notoSansSC(size: 15, weight: .regular))
                .foregroundStyle(AppTheme.primaryText)

            Spacer(minLength: 8)

            Text(value)
                .font(AppTheme.notoSansSC(size: 14, weight: .regular))
                .foregroundStyle(AppTheme.secondaryText)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)

            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppTheme.secondaryText)
            }
        }
        .padding(.vertical, 16)
    }
}

#Preview {
    CompatibleNavigationStack {
        DeviceAboutView(ble: AstraA1BleManager())
            .environmentObject(AuthSession())
    }
}
