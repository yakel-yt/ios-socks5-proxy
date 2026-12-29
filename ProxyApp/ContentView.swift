//
//  ContentView.swift
//  ProxyApp
//
//  Minimal dark-mode status UI: proxy state, port, active connections,
//  live byte counters. No settings screen is strictly needed -- the port
//  is fixed at 1080 to match the Windows tunnel's expectation, but a toggle
//  is included in case you want to stop/start the proxy manually (e.g. to
//  free the port, or to stop burning a trickle of battery on the silent
//  audio loop when you're not tethering).
//

import SwiftUI

struct ContentView: View {
    @ObservedObject private var stats = Socks5Server.shared.stats

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer().frame(height: 12)

                VStack(spacing: 4) {
                    Image(systemName: stats.isRunning ? "antenna.radiowaves.left.and.right.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 54))
                        .foregroundColor(stats.isRunning ? .green : .orange)
                    Text(stats.isRunning ? "Running" : "Stopped")
                        .font(.title2).bold()
                        .foregroundColor(.white)
                    Text("127.0.0.1:\(String(stats.port))")
                        .font(.footnote.monospaced())
                        .foregroundColor(.gray)
                }

                statRow(label: "Active Connections", value: "\(stats.activeConnections)")
                statRow(label: "Uploaded", value: byteString(stats.bytesUp))
                statRow(label: "Downloaded", value: byteString(stats.bytesDown))

                if let error = stats.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Button(action: toggle) {
                    Text(stats.isRunning ? "Stop Proxy" : "Start Proxy")
                        .font(.headline)
                        .foregroundColor(.black)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(stats.isRunning ? Color.red : Color.green)
                        .cornerRadius(14)
                }
                .padding(.horizontal, 32)
                .padding(.top, 8)

                Spacer()

                Text("Keep this app open (background audio keeps it alive\nwhen the screen locks). Connect the Windows tunnel\nto start routing traffic through this phone's data.")
                    .font(.caption2)
                    .foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func toggle() {
        if stats.isRunning {
            Socks5Server.shared.stop()
        } else {
            Socks5Server.shared.start(port: stats.port)
        }
    }

    private func statRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .foregroundColor(.gray)
            Spacer()
            Text(value)
                .foregroundColor(.white)
                .fontWeight(.semibold)
                .monospacedDigit()
        }
        .padding(.horizontal, 32)
    }

    private func byteString(_ bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var unitIndex = 0
        while value >= 1024 && unitIndex < units.count - 1 {
            value /= 1024
            unitIndex += 1
        }
        return String(format: "%.1f %@", value, units[unitIndex])
    }
}

#Preview {
    ContentView()
}
