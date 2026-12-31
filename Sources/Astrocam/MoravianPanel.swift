import SwiftUI
import AstroCore

/// A Moravian camera's controls, in the place of the Atik's option table: gain with its dB and times-signal value,
/// read mode, filter wheel, fan, window heating, cooling ramp and temperatures, preflash, hardware trigger and GPS.
/// Each control shows only where the camera reports the feature.
struct MoravianOptionsPanel: View {
    @ObservedObject var model: CameraModel
    let caps: MoravianCaps
    @State private var preflashTime = 0.0
    @State private var preflashClears = 2

    var body: some View {
        Panel("All camera options", collapsed: false, onExpand: { model.refreshAdvanced() }) {
            if let m = model.advanced?.moravian {
                if caps.hasGain { gain(m) }
                if caps.readModes.count > 1 {
                    Picker("Read mode", selection: Binding(get: { m.readMode }, set: { model.setAdvanced(.moravian(.readMode($0)), "Read mode \(caps.readModes[$0])") })) {
                        ForEach(caps.readModes.indices, id: \.self) { Text(caps.readModes[$0]).tag($0) }
                    }
                    .font(.system(size: 13.5)).disabled(model.running)
                    .help("The camera's readout modes. They change noise, full-well depth and speed; the converter depth can change too.")
                }
                if !caps.filters.isEmpty { wheel(m) }
                if caps.hasFan { level("Fan", m.fan, caps.maxFan, "Cooling fan speed (0 is off)") { model.setAdvanced(.moravian(.fan($0)), "Fan \($0)") } }
                if caps.hasWindowHeating {
                    level("Window heat", m.windowHeating, caps.maxWindowHeating, "Heat the chip window to keep dew off (0 is off)") { model.setAdvanced(.moravian(.windowHeating($0)), "Window heating \($0)") }
                }
                if caps.hasCooler { cooler(m) }
                if caps.hasTrigger {
                    Toggle("Wait for hardware trigger", isOn: Binding(get: { m.triggered }, set: { model.setAdvanced(.moravian(.trigger($0)), "Trigger \($0 ? "on" : "off")") }))
                        .font(.system(size: 13.5)).disabled(model.running)
                        .help("Each exposure starts when the camera sees a signal on its trigger port. Stop ends the wait.")
                }
                if caps.hasPreflash { preflash(m) }
                if let g = m.gps {
                    Readout("GPS", g.fix ? String(format: "%.4f, %.4f, %d satellites", g.latitude, g.longitude, g.satellites) : "no fix, \(g.satellites) satellites")
                        .help("With enough satellites the camera stamps each frame with GPS time, and DATE-OBS uses it.")
                }
                Text(capabilityLine).font(.system(size: 12)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var capabilityLine: String {
        var f: [String] = []
        if caps.hasShutter { f.append("mechanical shutter") }
        if caps.hasElectronicShutter { f.append("electronic shutter") }
        if caps.hasContinuous { f.append("continuous exposures (not used)") }
        if caps.hasGuidePort { f.append("guide port (not used)") }
        return f.isEmpty ? "" : "The camera reports: " + f.joined(separator: ", ") + "."
    }

    @ViewBuilder private func gain(_ m: MoravianState) -> some View {
        HStack(spacing: 6) {
            Text("Gain").foregroundStyle(.secondary)
            IntField(title: "gain", value: Binding(get: { m.gain }, set: { let v = min(max($0, 0), caps.gainMax); model.setAdvanced(.moravian(.gain(v)), "Gain \(v)") }), width: 56, live: false)
            Text("0–\(caps.gainMax)").foregroundStyle(.tertiary)
            Spacer()
            if let db = m.gainDB, let x = m.gainTimes { Text(String(format: "%.1f dB, ×%.2f", db, x)).foregroundStyle(.secondary) }
        }
        .font(.system(size: 13.5))
        .help("The camera's gain register. The library converts it to dB and times-signal for display." + (m.electronsPerADU.map { String(format: " At this setting: %.3f electrons per count.", $0) } ?? ""))
        if caps.gainMax > 0 {
            Slider(value: Binding(get: { Double(m.gain) }, set: { model.setAdvanced(.moravian(.gain(Int($0))), "Gain \(Int($0))") }), in: 0...Double(caps.gainMax), step: 1)
        }
    }

    @ViewBuilder private func wheel(_ m: MoravianState) -> some View {
        HStack(spacing: 6) {
            Picker("Filter", selection: Binding(get: { m.filter ?? -1 }, set: { if $0 >= 0 { model.setAdvanced(.moravian(.filter($0)), "Filter \(caps.filters[$0].name)") } })) {
                if m.filter == nil { Text("Not set").tag(-1) }
                ForEach(caps.filters.indices, id: \.self) { Text(caps.filters[$0].name).tag($0) }
            }
            .disabled(model.running)
            Button("Reinit") { model.setAdvanced(.moravian(.rescanFilters), "Filter wheel reinitialized") }.buttonStyle(ChipStyle()).disabled(model.running)
                .help("Reinitialize the wheel and read its filter list again")
        }
        .font(.system(size: 13.5))
        .help("The camera's internal filter wheel. The name goes in the FILTER keyword. Names come from gxccd.ini (see the README); without one the filters are numbered.")
    }

    @ViewBuilder private func level(_ title: String, _ value: Int, _ maxValue: Int, _ help: String, set: @escaping (Int) -> Void) -> some View {
        if maxValue <= 1 {
            Toggle(title, isOn: Binding(get: { value > 0 }, set: { set($0 ? 1 : 0) })).font(.system(size: 13.5)).help(help)
        } else {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Slider(value: Binding(get: { Double(value) }, set: { set(Int($0)) }), in: 0...Double(maxValue), step: 1)
            }.font(.system(size: 13.5)).help(help)
        }
    }

    @ViewBuilder private func cooler(_ m: MoravianState) -> some View {
        HStack(spacing: 6) {
            Text("Cooling ramp").foregroundStyle(.secondary)
            NumberField(title: "°C/min", value: Binding(get: { m.ramp }, set: { model.setAdvanced(.moravian(.ramp($0)), String(format: "Cooling ramp %.1f °C/min", $0)) }),
                        width: 52, format: .number.precision(.fractionLength(0...1)))
            Text("°C/min").foregroundStyle(.secondary)
        }
        .font(.system(size: 13.5))
        .help("The fastest the library changes the sensor temperature, for Cool and Warm Up alike")
        if let h = m.hotTemperature { Readout("Hot side", String(format: "%.1f °C", h)).help("Temperature of the cooler's hot side") }
        if let t = m.cameraTemperature { Readout("Camera inside", String(format: "%.1f °C", t)) }
        if let t = m.environmentTemperature { Readout("Air", String(format: "%.1f °C", t)).help("Ambient air temperature; Warm Up ramps the sensor to it") }
        if let v = m.supplyVoltage { Readout("Supply", String(format: "%.1f V", v)) }
    }

    @ViewBuilder private func preflash(_ m: MoravianState) -> some View {
        HStack(spacing: 6) {
            Text("Preflash").foregroundStyle(.secondary)
            NumberField(title: "s", value: Binding(get: { preflashTime }, set: { preflashTime = max(0, $0) }), width: 46, format: .number.precision(.fractionLength(0...2)))
            Text("s, clears").foregroundStyle(.secondary)
            IntField(title: "clears", value: Binding(get: { preflashClears }, set: { preflashClears = min(max($0, 2), 5) }), width: 34, live: false)
            Spacer()
            Button("Set") { model.setAdvanced(.moravian(.preflash(time: preflashTime, clears: preflashClears)), "Preflash \(preflashTime) s") }.buttonStyle(ChipStyle())
        }
        .font(.system(size: 13.5))
        .help("Saturate the chip with the camera's LED before each exposure, then clear it (CCD cameras; 0 s turns it off). Now \(m.preflashTime) s.")
    }
}
