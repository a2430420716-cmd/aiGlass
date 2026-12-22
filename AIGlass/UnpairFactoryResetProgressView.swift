import SwiftUI

struct UnpairFactoryResetProgressView: View {
    var showsSteps = true

    var body: some View {
        ZStack {
            Color.black.opacity(0.35).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    ProgressView()
                    Text(L10n.t("等待眼镜恢复出厂设置", "Waiting for Glasses to Reset"))
                        .font(.headline)
                }
            }
            .padding(24)
            .background(AppTheme.cardBackground)
            .foregroundStyle(AppTheme.primaryText)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(24)
        }
    }
}
