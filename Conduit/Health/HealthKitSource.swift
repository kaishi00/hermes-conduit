//
//  HealthKitSource.swift
//  Conduit
//
//  Reads Apple Health for health sync: totals through HealthKit's own
//  statistics (so iPhone and Watch merge the way the Health app shows
//  them), and workouts, sleep and raw readings through anchored queries,
//  which also report deletions. Read-only: Conduit never writes to Health.
//
//  HealthKit can't be read while the phone is locked with data protection
//  on; those reads fail with `errorDatabaseInaccessible`, which the engine
//  treats as "later", never as a failure.
//

import Foundation
import HealthKit
import os

/// What the sync engine needs from Apple Health. Tests use a fake.
protocol HealthDataSource: AnyObject {
    var isAvailable: Bool { get }
    /// Detailed readings read the same types as the summaries, so `detailed`
    /// asks for nothing more today; it's passed for sources that differ.
    func requestAuthorization(for categories: Set<HealthCategory>, detailed: Set<HealthCategory>) async throws
    /// Asks only when some type the shared categories read hasn't been
    /// asked about yet: an update that reads more (issue 3459) asks for the
    /// new types alone. Foreground only, as it may show Health's sheet.
    /// True when it asked.
    func requestAuthorizationIfNeeded(for categories: Set<HealthCategory>) async -> Bool
    /// Hourly or daily buckets for `metric` in [from, to).
    func buckets(_ metric: HealthMetric, grain: HealthGrain, from: Date, to: Date, calendar: Calendar) async throws -> [HealthBucket]
    func sleepSegments(from: Date, to: Date) async throws -> [HealthSleepSegment]
    /// New and deleted events since `anchor` for one stream, starting no
    /// earlier than `since`. `anchor` is opaque and goes back unchanged.
    func changes(_ stream: HealthEventStream, since: Date, anchor: Data?, limit: Int) async throws -> HealthEventChanges
    /// The earliest date Health keeps, for "All history".
    func earliestDate() -> Date
    /// When the oldest reading the history walk would send for these
    /// categories (their metrics and sleep) starts; nil when there is none.
    func oldestReading(in categories: Set<HealthCategory>) async throws -> Date?
    /// Wakes Conduit in the background when these streams change.
    func observe(_ categories: Set<HealthCategory>, onChange: @escaping (_ done: @escaping () -> Void) -> Void) async
    func stopObserving() async
}

/// A stream of events with its own anchor.
enum HealthEventStream: Hashable {
    case workouts
    case sleep
    /// The logged days of a period (Cycle tracking).
    case cycle
    case samples(HealthMetric)
    /// A category's logged entries that the host keeps, read as one stream
    /// (issue 3577).
    case records(HealthCategory, [HealthRecord])

    /// Where `records` streams' anchors start: walkHistoryAgain drops them all.
    static let recordsPrefix = "records."

    var key: String {
        switch self {
        case .workouts: return "workouts"
        case .sleep: return "sleep"
        case .cycle: return "cycle"
        case .samples(let metric): return "samples.\(metric.rawValue)"
        case .records(let category, let records):
            // The types are in the key: when the host keeps more (a plugin
            // update), the stream reads from the start for them, and the host
            // keeps what it has by id.
            return "\(Self.recordsPrefix)\(category.rawValue).\(Self.fingerprint(records.map(\.rawValue).sorted()))"
        }
    }

    /// FNV-1a over the names: the same on every launch, unlike hashValue.
    private static func fingerprint(_ names: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in names.joined(separator: ",").utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(hash, radix: 16)
    }
}

struct HealthEventChanges {
    var added: [HealthEvent]
    var deleted: [String]
    var anchor: Data?
    /// More waits behind this page.
    var more: Bool
}

enum HealthDataSourceError: Error {
    /// Locked phone: Health is unreadable until the user unlocks it.
    case locked
    case unavailable
}

final class HealthKitDataSource: HealthDataSource {
    private static let log = Logger(subsystem: "com.milim.relay", category: "health-sync")
    private let store = HKHealthStore()
    private var observers: [HKObserverQuery] = []
    /// Bumped by every stop, so an `observe` overtaken by a later stop or
    /// observe leaves nothing running.
    private var generation = 0
    private let lock = NSLock()

    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    // MARK: Types

    /// The type HealthKit reads `metric` from, or nil on an iOS that
    /// doesn't have it yet (cycling metrics came with iOS 17, rowing and
    /// paddling with 18, HRV RMSSD with 27): built from its identifier's
    /// raw value, so one table covers every iOS this runs on.
    static func quantityType(_ metric: HealthMetric) -> HKQuantityType? {
        let identifier = HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifier" + healthKitName(metric))
        return HKObjectType.quantityType(forIdentifier: identifier)
    }

    /// The type a logged entry is read from, or nil on an iOS without it
    /// (bleeding during or after pregnancy and sleep apnea notifications
    /// came with iOS 18, hypertension notifications with 26.2, menopausal
    /// state and bleeding after menopause with 27).
    static func categoryType(_ record: HealthRecord) -> HKCategoryType? {
        let identifier = HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifier" + healthKitName(record))
        return HKObjectType.categoryType(forIdentifier: identifier)
    }

    /// HealthKit's name for `metric`, after "HKQuantityTypeIdentifier".
    static func healthKitName(_ metric: HealthMetric) -> String {
        switch metric {
        case .steps: return "StepCount"
        case .distanceWalkingRunning: return "DistanceWalkingRunning"
        case .distanceCycling: return "DistanceCycling"
        case .activeEnergy: return "ActiveEnergyBurned"
        case .exerciseTime: return "AppleExerciseTime"
        case .standTime: return "AppleStandTime"
        case .flightsClimbed: return "FlightsClimbed"
        case .heartRate: return "HeartRate"
        case .restingHeartRate: return "RestingHeartRate"
        case .walkingHeartRateAverage: return "WalkingHeartRateAverage"
        case .heartRateVariability: return "HeartRateVariabilitySDNN"
        case .oxygenSaturation: return "OxygenSaturation"
        case .respiratoryRate: return "RespiratoryRate"
        case .bloodPressureSystolic: return "BloodPressureSystolic"
        case .bloodPressureDiastolic: return "BloodPressureDiastolic"
        case .wristTemperature: return "AppleSleepingWristTemperature"
        case .bodyMass: return "BodyMass"
        case .bodyFatPercentage: return "BodyFatPercentage"
        case .height: return "Height"
        case .vo2Max: return "VO2Max"
        case .walkingSpeed: return "WalkingSpeed"
        case .sixMinuteWalkDistance: return "SixMinuteWalkTestDistance"
        case .basalEnergy: return "BasalEnergyBurned"
        case .timeInDaylight: return "TimeInDaylight"
        case .physicalEffort: return "PhysicalEffort"
        case .runningSpeed: return "RunningSpeed"
        case .runningStrideLength: return "RunningStrideLength"
        case .runningGroundContactTime: return "RunningGroundContactTime"
        case .runningVerticalOscillation: return "RunningVerticalOscillation"
        case .runningPower: return "RunningPower"
        case .walkingStepLength: return "WalkingStepLength"
        case .walkingDoubleSupport: return "WalkingDoubleSupportPercentage"
        case .walkingAsymmetry: return "WalkingAsymmetryPercentage"
        case .stairAscentSpeed: return "StairAscentSpeed"
        case .stairDescentSpeed: return "StairDescentSpeed"
        case .walkingSteadiness: return "AppleWalkingSteadiness"
        case .moveTime: return "AppleMoveTime"
        case .distanceSwimming: return "DistanceSwimming"
        case .swimmingStrokes: return "SwimmingStrokeCount"
        case .distanceWheelchair: return "DistanceWheelchair"
        case .pushCount: return "PushCount"
        case .distanceDownhillSnowSports: return "DistanceDownhillSnowSports"
        case .distanceCrossCountrySkiing: return "DistanceCrossCountrySkiing"
        case .distancePaddleSports: return "DistancePaddleSports"
        case .distanceRowing: return "DistanceRowing"
        case .distanceSkatingSports: return "DistanceSkatingSports"
        case .nikeFuel: return "NikeFuel"
        case .heartRateRecovery: return "HeartRateRecoveryOneMinute"
        case .afibBurden: return "AtrialFibrillationBurden"
        case .heartRateVariabilityRmssd: return "HeartRateVariabilityRMSSD"
        case .bodyTemperature: return "BodyTemperature"
        case .sleepingBreathingDisturbances: return "AppleSleepingBreathingDisturbances"
        case .forcedExpiratoryVolume1: return "ForcedExpiratoryVolume1"
        case .forcedVitalCapacity: return "ForcedVitalCapacity"
        case .peakExpiratoryFlow: return "PeakExpiratoryFlowRate"
        case .bodyMassIndex: return "BodyMassIndex"
        case .leanBodyMass: return "LeanBodyMass"
        case .waistCircumference: return "WaistCircumference"
        case .cyclingSpeed: return "CyclingSpeed"
        case .cyclingPower: return "CyclingPower"
        case .cyclingCadence: return "CyclingCadence"
        case .cyclingFtp: return "CyclingFunctionalThresholdPower"
        case .crossCountrySkiingSpeed: return "CrossCountrySkiingSpeed"
        case .paddleSportsSpeed: return "PaddleSportsSpeed"
        case .rowingSpeed: return "RowingSpeed"
        case .workoutEffort: return "WorkoutEffortScore"
        case .estimatedWorkoutEffort: return "EstimatedWorkoutEffortScore"
        case .basalBodyTemperature: return "BasalBodyTemperature"
        case .environmentalAudioExposure: return "EnvironmentalAudioExposure"
        case .headphoneAudioExposure: return "HeadphoneAudioExposure"
        case .environmentalSoundReduction: return "EnvironmentalSoundReduction"
        case .bloodGlucose: return "BloodGlucose"
        case .insulinDelivery: return "InsulinDelivery"
        case .inhalerUsage: return "InhalerUsage"
        case .falls: return "NumberOfTimesFallen"
        case .electrodermalActivity: return "ElectrodermalActivity"
        case .perfusionIndex: return "PeripheralPerfusionIndex"
        case .bloodAlcohol: return "BloodAlcoholContent"
        case .alcoholicDrinks: return "NumberOfAlcoholicBeverages"
        case .uvExposure: return "UVExposure"
        case .underwaterDepth: return "UnderwaterDepth"
        case .waterTemperature: return "WaterTemperature"
        case .dietaryEnergy: return "DietaryEnergyConsumed"
        case .dietaryWater: return "DietaryWater"
        case .dietaryCaffeine: return "DietaryCaffeine"
        case .dietaryProtein: return "DietaryProtein"
        case .dietaryCarbohydrates: return "DietaryCarbohydrates"
        case .dietarySugar: return "DietarySugar"
        case .dietaryFiber: return "DietaryFiber"
        case .dietaryFat: return "DietaryFatTotal"
        case .dietaryFatSaturated: return "DietaryFatSaturated"
        case .dietaryFatMonounsaturated: return "DietaryFatMonounsaturated"
        case .dietaryFatPolyunsaturated: return "DietaryFatPolyunsaturated"
        case .dietaryCholesterol: return "DietaryCholesterol"
        case .dietarySodium: return "DietarySodium"
        case .dietaryPotassium: return "DietaryPotassium"
        case .dietaryChloride: return "DietaryChloride"
        case .dietaryCalcium: return "DietaryCalcium"
        case .dietaryIron: return "DietaryIron"
        case .dietaryMagnesium: return "DietaryMagnesium"
        case .dietaryPhosphorus: return "DietaryPhosphorus"
        case .dietaryZinc: return "DietaryZinc"
        case .dietaryCopper: return "DietaryCopper"
        case .dietaryManganese: return "DietaryManganese"
        case .dietarySelenium: return "DietarySelenium"
        case .dietaryIodine: return "DietaryIodine"
        case .dietaryChromium: return "DietaryChromium"
        case .dietaryMolybdenum: return "DietaryMolybdenum"
        case .dietaryVitaminA: return "DietaryVitaminA"
        case .dietaryVitaminB6: return "DietaryVitaminB6"
        case .dietaryVitaminB12: return "DietaryVitaminB12"
        case .dietaryVitaminC: return "DietaryVitaminC"
        case .dietaryVitaminD: return "DietaryVitaminD"
        case .dietaryVitaminE: return "DietaryVitaminE"
        case .dietaryVitaminK: return "DietaryVitaminK"
        case .dietaryThiamin: return "DietaryThiamin"
        case .dietaryRiboflavin: return "DietaryRiboflavin"
        case .dietaryNiacin: return "DietaryNiacin"
        case .dietaryFolate: return "DietaryFolate"
        case .dietaryBiotin: return "DietaryBiotin"
        case .dietaryPantothenicAcid: return "DietaryPantothenicAcid"
        }
    }

    /// HealthKit's name for `record`, after "HKCategoryTypeIdentifier".
    static func healthKitName(_ record: HealthRecord) -> String {
        switch record {
        case .abdominalCramps: return "AbdominalCramps"
        case .bloating: return "Bloating"
        case .constipation: return "Constipation"
        case .diarrhea: return "Diarrhea"
        case .heartburn: return "Heartburn"
        case .nausea: return "Nausea"
        case .vomiting: return "Vomiting"
        case .appetiteChanges: return "AppetiteChanges"
        case .chills: return "Chills"
        case .dizziness: return "Dizziness"
        case .fainting: return "Fainting"
        case .fatigue: return "Fatigue"
        case .fever: return "Fever"
        case .generalizedBodyAche: return "GeneralizedBodyAche"
        case .hotFlashes: return "HotFlashes"
        case .chestTightnessOrPain: return "ChestTightnessOrPain"
        case .coughing: return "Coughing"
        case .rapidPoundingOrFlutteringHeartbeat: return "RapidPoundingOrFlutteringHeartbeat"
        case .shortnessOfBreath: return "ShortnessOfBreath"
        case .skippedHeartbeat: return "SkippedHeartbeat"
        case .wheezing: return "Wheezing"
        case .lowerBackPain: return "LowerBackPain"
        case .headache: return "Headache"
        case .memoryLapse: return "MemoryLapse"
        case .moodChanges: return "MoodChanges"
        case .lossOfSmell: return "LossOfSmell"
        case .lossOfTaste: return "LossOfTaste"
        case .runnyNose: return "RunnyNose"
        case .soreThroat: return "SoreThroat"
        case .sinusCongestion: return "SinusCongestion"
        case .breastPain: return "BreastPain"
        case .pelvicPain: return "PelvicPain"
        case .vaginalDryness: return "VaginalDryness"
        case .acne: return "Acne"
        case .drySkin: return "DrySkin"
        case .hairLoss: return "HairLoss"
        case .nightSweats: return "NightSweats"
        case .sleepChanges: return "SleepChanges"
        case .bladderIncontinence: return "BladderIncontinence"
        case .bleedingAfterMenopause: return "BleedingAfterMenopause"
        case .bleedingAfterPregnancy: return "BleedingAfterPregnancy"
        case .bleedingDuringPregnancy: return "BleedingDuringPregnancy"
        case .cervicalMucusQuality: return "CervicalMucusQuality"
        case .contraceptive: return "Contraceptive"
        case .infrequentMenstrualCycles: return "InfrequentMenstrualCycles"
        case .intermenstrualBleeding: return "IntermenstrualBleeding"
        case .irregularMenstrualCycles: return "IrregularMenstrualCycles"
        case .lactation: return "Lactation"
        case .menopausalState: return "MenopausalState"
        case .ovulationTestResult: return "OvulationTestResult"
        case .persistentIntermenstrualBleeding: return "PersistentIntermenstrualBleeding"
        case .pregnancy: return "Pregnancy"
        case .pregnancyTestResult: return "PregnancyTestResult"
        case .progesteroneTestResult: return "ProgesteroneTestResult"
        case .prolongedMenstrualPeriods: return "ProlongedMenstrualPeriods"
        case .sexualActivity: return "SexualActivity"
        case .standHour: return "AppleStandHour"
        case .lowCardioFitnessEvent: return "LowCardioFitnessEvent"
        case .walkingSteadinessEvent: return "AppleWalkingSteadinessEvent"
        case .highHeartRateEvent: return "HighHeartRateEvent"
        case .lowHeartRateEvent: return "LowHeartRateEvent"
        case .irregularHeartRhythmEvent: return "IrregularHeartRhythmEvent"
        case .hypertensionEvent: return "HypertensionEvent"
        case .sleepApneaEvent: return "SleepApneaEvent"
        // Renamed from audioExposureEvent in iOS 14; the raw value kept the old name.
        case .environmentalAudioExposureEvent: return "AudioExposureEvent"
        case .headphoneAudioExposureEvent: return "HeadphoneAudioExposureEvent"
        case .mindfulSession: return "MindfulSession"
        case .handwashingEvent: return "HandwashingEvent"
        case .toothbrushingEvent: return "ToothbrushingEvent"
        }
    }

    /// The HealthKit unit for `metric`, and the factor to the host's unit
    /// (HealthKit's percent is a fraction).
    static func unit(_ metric: HealthMetric) -> (HKUnit, Double) {
        switch metric.unit {
        case "count": return (.count(), 1)
        case "m": return (.meter(), 1)
        case "kcal": return (.kilocalorie(), 1)
        case "min": return (.minute(), 1)
        case "count/min": return (.count().unitDivided(by: .minute()), 1)
        case "ms": return (.secondUnit(with: .milli), 1)
        case "%": return (.percent(), 100)
        case "mmHg": return (.millimeterOfMercury(), 1)
        case "degC": return (.degreeCelsius(), 1)
        case "kg": return (.gramUnit(with: .kilo), 1)
        case "mL/(kg*min)": return (HKUnit(from: "ml/kg*min"), 1)
        case "m/s": return (.meter().unitDivided(by: .second()), 1)
        case "kcal/(hr*kg)": return (.kilocalorie().unitDivided(by: .hour().unitMultiplied(by: .gramUnit(with: .kilo))), 1)
        case "cm": return (.meterUnit(with: .centi), 1)
        case "W": return (.watt(), 1)
        case "L": return (.liter(), 1)
        case "L/min": return (.liter().unitDivided(by: .minute()), 1)
        case "mL": return (.literUnit(with: .milli), 1)
        case "g": return (.gram(), 1)
        case "mg": return (.gramUnit(with: .milli), 1)
        case "mcg": return (.gramUnit(with: .micro), 1)
        case "mg/dL": return (.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)), 1)
        case "IU": return (.internationalUnit(), 1)
        case "uS": return (.siemenUnit(with: .micro), 1)
        case "dBASPL": return (.decibelAWeightedSoundPressureLevel(), 1)
        case "score":
            return (.appleEffortScore(), 1)
        default: return (.count(), 1)
        }
    }

    static func readTypes(for categories: Set<HealthCategory>) -> Set<HKObjectType> {
        var types: Set<HKObjectType> = []
        for category in categories {
            for metric in category.metrics {
                if let type = quantityType(metric) { types.insert(type) }
            }
            for record in category.records {
                if let type = categoryType(record) { types.insert(type) }
            }
            switch category {
            case .sleep: types.insert(HKCategoryType(.sleepAnalysis))
            case .cycle: types.insert(HKCategoryType(.menstrualFlow))
            case .workouts:
                types.insert(HKObjectType.workoutType())
                // A workout's energy, distance and heart rate.
                types.insert(HKQuantityType(.activeEnergyBurned))
                types.insert(HKQuantityType(.distanceWalkingRunning))
                types.insert(HKQuantityType(.distanceCycling))
                types.insert(HKQuantityType(.distanceSwimming))
                types.insert(HKQuantityType(.heartRate))
            default: break
            }
        }
        return types
    }

    // MARK: HealthDataSource

    func requestAuthorization(for categories: Set<HealthCategory>, detailed: Set<HealthCategory>) async throws {
        guard isAvailable else { throw HealthDataSourceError.unavailable }
        try await store.requestAuthorization(toShare: [], read: Self.readTypes(for: categories))
    }

    func requestAuthorizationIfNeeded(for categories: Set<HealthCategory>) async -> Bool {
        guard isAvailable else { return false }
        let types = Self.readTypes(for: categories)
        guard (try? await store.statusForAuthorizationRequest(toShare: [], read: types)) == .shouldRequest else { return false }
        do {
            try await store.requestAuthorization(toShare: [], read: types)
            return true
        } catch {
            Self.log.error("Health authorization failed: \(LogRedaction.message(error), privacy: .public)")
            return false
        }
    }

    func buckets(_ metric: HealthMetric, grain: HealthGrain, from: Date, to: Date, calendar: Calendar) async throws -> [HealthBucket] {
        // A type this iOS doesn't have has nothing to read.
        guard let type = Self.quantityType(metric) else { return [] }
        let (unit, factor) = Self.unit(metric)
        let options: HKStatisticsOptions = metric.aggregation == .sum
            ? .cumulativeSum
            : [.discreteMin, .discreteAverage, .discreteMax]
        let interval = grain == .hour ? DateComponents(hour: 1) : DateComponents(day: 1)
        let predicate = HKQuery.predicateForSamples(withStart: from, end: to, options: .strictStartDate)
        let descriptor = HKStatisticsCollectionQueryDescriptor(
            predicate: HKSamplePredicate.quantitySample(type: type, predicate: predicate),
            options: options,
            anchorDate: calendar.startOfDay(for: from),
            intervalComponents: interval
        )
        let collection: HKStatisticsCollection
        do {
            collection = try await descriptor.result(for: store)
        } catch {
            throw Self.mapped(error)
        }
        var buckets: [HealthBucket] = []
        collection.enumerateStatistics(from: from, to: to) { statistics, _ in
            guard statistics.startDate >= from, statistics.startDate < to else { return }
            var bucket = HealthBucket(start: statistics.startDate, end: statistics.endDate)
            if metric.aggregation == .sum {
                guard let sum = statistics.sumQuantity() else { return }
                bucket.sum = sum.doubleValue(for: unit) * factor
            } else {
                guard let avg = statistics.averageQuantity() else { return }
                bucket.avg = avg.doubleValue(for: unit) * factor
                bucket.min = statistics.minimumQuantity().map { $0.doubleValue(for: unit) * factor }
                bucket.max = statistics.maximumQuantity().map { $0.doubleValue(for: unit) * factor }
            }
            buckets.append(bucket)
        }
        return buckets
    }

    func sleepSegments(from: Date, to: Date) async throws -> [HealthSleepSegment] {
        let predicate = HKQuery.predicateForSamples(withStart: from, end: to, options: .strictStartDate)
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
            sortDescriptors: [SortDescriptor(\.startDate)]
        )
        do {
            return try await descriptor.result(for: store).compactMap(Self.segment)
        } catch {
            throw Self.mapped(error)
        }
    }

    func changes(_ stream: HealthEventStream, since: Date, anchor: Data?, limit: Int) async throws -> HealthEventChanges {
        let predicate = HKQuery.predicateForSamples(withStart: since, end: nil, options: .strictStartDate)
        let previous = anchor.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: $0) }
        do {
            switch stream {
            case .workouts:
                let descriptor = HKAnchoredObjectQueryDescriptor(
                    predicates: [.workout(predicate)], anchor: previous, limit: limit)
                let result = try await descriptor.result(for: store)
                return HealthEventChanges(
                    added: result.addedSamples.map(Self.event),
                    deleted: result.deletedObjects.map { $0.uuid.uuidString },
                    anchor: Self.archived(result.newAnchor),
                    more: result.addedSamples.count + result.deletedObjects.count >= limit)
            case .sleep:
                let descriptor = HKAnchoredObjectQueryDescriptor(
                    predicates: [.categorySample(type: HKCategoryType(.sleepAnalysis), predicate: predicate)],
                    anchor: previous, limit: limit)
                let result = try await descriptor.result(for: store)
                return HealthEventChanges(
                    added: result.addedSamples.compactMap(Self.segment).map(Self.event),
                    deleted: result.deletedObjects.map { $0.uuid.uuidString },
                    anchor: Self.archived(result.newAnchor),
                    more: result.addedSamples.count + result.deletedObjects.count >= limit)
            case .cycle:
                let descriptor = HKAnchoredObjectQueryDescriptor(
                    predicates: [.categorySample(type: HKCategoryType(.menstrualFlow), predicate: predicate)],
                    anchor: previous, limit: limit)
                let result = try await descriptor.result(for: store)
                return HealthEventChanges(
                    added: result.addedSamples.compactMap(Self.cycleEvent),
                    deleted: result.deletedObjects.map { $0.uuid.uuidString },
                    anchor: Self.archived(result.newAnchor),
                    more: result.addedSamples.count + result.deletedObjects.count >= limit)
            case .records(_, let records):
                // One query over the category's types, with one anchor. A
                // long entry (a pregnancy) that began before `since` and
                // still runs counts too.
                let overlapping = HKQuery.predicateForSamples(withStart: since, end: nil, options: [])
                let types = records.compactMap { record in Self.categoryType(record).map { (record, $0) } }
                guard !types.isEmpty else { return HealthEventChanges(added: [], deleted: [], anchor: anchor, more: false) }
                let byType = Dictionary(types.map { ($0.1.identifier, $0.0) }, uniquingKeysWith: { first, _ in first })
                let predicates: [HKSamplePredicate<HKCategorySample>] = types.map { _, type in
                    .categorySample(type: type, predicate: overlapping)
                }
                let descriptor = HKAnchoredObjectQueryDescriptor(predicates: predicates, anchor: previous, limit: limit)
                let result = try await descriptor.result(for: store)
                return HealthEventChanges(
                    added: result.addedSamples.compactMap { sample in
                        byType[sample.categoryType.identifier].flatMap { Self.recordEvent(sample, record: $0) }
                    },
                    deleted: result.deletedObjects.map { $0.uuid.uuidString },
                    anchor: Self.archived(result.newAnchor),
                    more: result.addedSamples.count + result.deletedObjects.count >= limit)
            case .samples(let metric):
                guard let type = Self.quantityType(metric) else {
                    return HealthEventChanges(added: [], deleted: [], anchor: anchor, more: false)
                }
                let descriptor = HKAnchoredObjectQueryDescriptor(
                    predicates: [.quantitySample(type: type, predicate: predicate)],
                    anchor: previous, limit: limit)
                let result = try await descriptor.result(for: store)
                let (unit, factor) = Self.unit(metric)
                return HealthEventChanges(
                    added: result.addedSamples.map { sample in
                        HealthEvent(id: sample.uuid.uuidString, kind: .sample, metric: metric.rawValue,
                                    start: sample.startDate, end: sample.endDate,
                                    value: sample.quantity.doubleValue(for: unit) * factor, unit: metric.unit,
                                    data: Self.sampleData(sample.metadata, metric: metric),
                                    source: sample.sourceRevision.source.name)
                    },
                    deleted: result.deletedObjects.map { $0.uuid.uuidString },
                    anchor: Self.archived(result.newAnchor),
                    more: result.addedSamples.count + result.deletedObjects.count >= limit)
            }
        } catch {
            throw Self.mapped(error)
        }
    }

    func earliestDate() -> Date { store.earliestPermittedSampleDate() }

    func oldestReading(in categories: Set<HealthCategory>) async throws -> Date? {
        var predicates: [HKSamplePredicate<HKSample>] = categories.flatMap(\.metrics).compactMap(Self.quantityType)
            .map { .sample(type: $0) }
        if categories.contains(.sleep) { predicates.append(.sample(type: HKCategoryType(.sleepAnalysis))) }
        guard !predicates.isEmpty else { return nil }
        // One query across the types, sorted, so only the oldest comes back.
        let descriptor = HKSampleQueryDescriptor(predicates: predicates, sortDescriptors: [SortDescriptor(\.startDate)], limit: 1)
        do {
            return try await descriptor.result(for: store).first?.startDate
        } catch {
            throw Self.mapped(error)
        }
    }

    func observe(_ categories: Set<HealthCategory>, onChange: @escaping (_ done: @escaping () -> Void) -> Void) async {
        let mine = await stopAll()
        var types: [HKSampleType] = []
        for category in categories {
            switch category {
            case .sleep: types.append(HKCategoryType(.sleepAnalysis))
            case .cycle: types.append(HKCategoryType(.menstrualFlow))
            case .workouts: types.append(HKObjectType.workoutType())
            case .symptoms:
                // Symptoms are all logged entries: every one of them wakes
                // Conduit, since a user logs a handful a day at most.
                types.append(contentsOf: category.records.compactMap(Self.categoryType).map { $0 as HKSampleType })
            default:
                // One type per category is enough to wake Conduit: a pass
                // reads every shared metric. Steps and heart rate change
                // most often.
                if let type = (category.metrics.first(where: { $0 == .steps || $0 == .heartRate })
                    ?? category.metrics.first).flatMap(Self.quantityType) {
                    types.append(type)
                }
            }
            // A logged entry (a mindful session, a Watch notification, a test
            // result) changes no metric, so each one wakes Conduit too. Stand
            // hours are left out: there are up to 24 a day, and steps wake
            // Activity anyway.
            if category != .symptoms {
                types.append(contentsOf: category.records.filter { $0 != .standHour }
                    .compactMap(Self.categoryType).map { $0 as HKSampleType })
            }
        }
        // Another stop or observe ran meanwhile: the latest one wins.
        guard lock.withLock({ generation == mine }) else { return }
        for type in types {
            let query = HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
                // An error means no data came with this call; HealthKit
                // retries later. Finish it so it isn't held open.
                guard error == nil else {
                    completion()
                    return
                }
                onChange { completion() }
            }
            // Recorded as it starts, so a stop running meanwhile sees it.
            let current = lock.withLock { () -> Bool in
                guard generation == mine else { return false }
                observers.append(query)
                return true
            }
            guard current else { return }
            store.execute(query)
            // Hourly is the most HealthKit allows for steps anyway, and an
            // agent gains nothing from minute-by-minute wakes.
            do {
                try await store.enableBackgroundDelivery(for: type, frequency: .hourly)
            } catch {
                // Without it only foreground and background-refresh passes run.
                Self.log.error("Health background delivery failed: \(LogRedaction.message(error), privacy: .public)")
            }
            if lock.withLock({ generation != mine }) {
                // Stopped while this was being turned on. The stop may have
                // run before the query did, so stop it again here. Delivery
                // stays on if a newer observe already owns it.
                store.stop(query)
                if lock.withLock({ observers.isEmpty }) {
                    try? await store.disableBackgroundDelivery(for: type)
                }
                return
            }
        }
    }

    func stopObserving() async {
        await stopAll()
    }

    /// The generation this stop started; a later stop or observe bumps it.
    @discardableResult
    private func stopAll() async -> Int {
        let (running, mine) = lock.withLock { () -> ([HKObserverQuery], Int) in
            generation += 1
            defer { observers = [] }
            return (observers, generation)
        }
        for query in running { store.stop(query) }
        try? await store.disableAllBackgroundDelivery()
        return mine
    }

    // MARK: Mapping

    private static func archived(_ anchor: HKQueryAnchor) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
    }

    private static func mapped(_ error: Error) -> Error {
        if let error = error as? HKError, error.code == .errorDatabaseInaccessible { return HealthDataSourceError.locked }
        return error
    }

    static func segment(_ sample: HKCategorySample) -> HealthSleepSegment? {
        let stage: HealthSleepStage
        switch HKCategoryValueSleepAnalysis(rawValue: sample.value) {
        case .inBed: stage = .inBed
        case .asleepUnspecified: stage = .asleep
        case .awake: stage = .awake
        case .asleepCore: stage = .core
        case .asleepDeep: stage = .deep
        case .asleepREM: stage = .rem
        default: return nil
        }
        let revision = sample.sourceRevision
        return HealthSleepSegment(
            id: sample.uuid.uuidString, stage: stage, start: sample.startDate, end: sample.endDate,
            source: revision.source.name, fromWatch: revision.productType?.hasPrefix("Watch") == true)
    }

    /// A logged day of a period, as health_store.py keeps it: its flow and
    /// whether it started a period. HealthKit's values, by number (their
    /// type was renamed in iOS 18): 1 unspecified, 2 light, 3 medium,
    /// 4 heavy, 5 none.
    static func cycleEvent(_ sample: HKCategorySample) -> HealthEvent? {
        let flows = [1: "unspecified", 2: "light", 3: "medium", 4: "heavy", 5: "none"]
        guard let flow = flows[sample.value] else { return nil }
        var data: [String: HealthValue] = ["flow": .text(flow)]
        if (sample.metadata?[HKMetadataKeyMenstrualCycleStart] as? NSNumber)?.boolValue == true {
            data["cycle_start"] = .number(1)
        }
        return HealthEvent(id: sample.uuid.uuidString, kind: .cycle, metric: HealthSyncState.cycleMetric,
                           start: sample.startDate, end: sample.endDate, data: data,
                           source: sample.sourceRevision.source.name)
    }

    /// A logged entry, as health_store.py keeps it: its type, and its value
    /// in RECORD_VALUES' words where its type has one. Nil for a value this
    /// release doesn't know (a newer iOS may add some).
    static func recordEvent(_ sample: HKCategorySample, record: HealthRecord) -> HealthEvent? {
        var data: [String: HealthValue] = [:]
        if record.values != .entryOnly {
            guard let value = recordValue(sample.value, record.values) else { return nil }
            data["value"] = .text(value)
        }
        switch record {
        case .sexualActivity:
            if let used = sample.metadata?[HKMetadataKeySexualActivityProtectionUsed] as? NSNumber {
                data["protection_used"] = .number(used.boolValue ? 1 : 0)
            }
        case .highHeartRateEvent, .lowHeartRateEvent:
            if let threshold = sample.metadata?[HKMetadataKeyHeartRateEventThreshold] as? HKQuantity,
               threshold.is(compatibleWith: .count().unitDivided(by: .minute())) {
                data["threshold"] = .number(threshold.doubleValue(for: .count().unitDivided(by: .minute())).rounded())
            }
        case .environmentalAudioExposureEvent, .headphoneAudioExposureEvent:
            if let level = sample.metadata?[HKMetadataKeyAudioExposureLevel] as? HKQuantity,
               level.is(compatibleWith: .decibelAWeightedSoundPressureLevel()) {
                data["level"] = .number(level.doubleValue(for: .decibelAWeightedSoundPressureLevel()).rounded())
            }
        default: break
        }
        return HealthEvent(id: sample.uuid.uuidString, kind: .record, metric: record.rawValue,
                           start: sample.startDate, end: sample.endDate, data: data,
                           source: sample.sourceRevision.source.name)
    }

    /// The longest text the host keeps in an event's data (health_store.py's
    /// MAX_TEXT_CHARS): longer refuses the event, so it is cut instead.
    static let longestDataText = 120

    /// What a detailed reading says besides its value (issue 5197). A
    /// nutrition app writes one sample per nutrient for each food logged:
    /// `food` names it, and `sync_id` and `external_id` pass on the ids the
    /// app gave the sample. They group a food's samples back into one entry
    /// only when the app shares one id across them; HealthKit doesn't ask it
    /// to, so a reader treats them as hints and copes without them.
    static func sampleData(_ metadata: [String: Any]?, metric: HealthMetric) -> [String: HealthValue] {
        guard metric.category == .nutrition, let metadata else { return [:] }
        var data: [String: HealthValue] = [:]
        for (key, name, isID) in [(HKMetadataKeyFoodType, "food", false),
                                  (HKMetadataKeySyncIdentifier, "sync_id", true),
                                  (HKMetadataKeyExternalUUID, "external_id", true)] {
            guard let text = (metadata[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            // Python counts code points, not characters: measure by scalars.
            // A cut name still names the food, but a cut id could match
            // another entry's, so an id too long to keep is left out.
            if text.unicodeScalars.count > longestDataText {
                if isID { continue }
                data[name] = .text(String(String.UnicodeScalarView(text.unicodeScalars.prefix(longestDataText))))
            } else {
                data[name] = .text(text)
            }
        }
        return data
    }

    /// A category sample's value in the words the host keeps.
    static func recordValue(_ value: Int, _ values: HealthRecordValues) -> String? {
        switch values {
        case .entryOnly:
            return nil
        case .severity:
            switch HKCategoryValueSeverity(rawValue: value) {
            case .unspecified: return "unspecified"
            case .notPresent: return "not_present"
            case .mild: return "mild"
            case .moderate: return "moderate"
            case .severe: return "severe"
            default: return nil
            }
        case .appetite:
            switch HKCategoryValueAppetiteChanges(rawValue: value) {
            case .unspecified: return "unspecified"
            case .noChange: return "no_change"
            case .decreased: return "decreased"
            case .increased: return "increased"
            default: return nil
            }
        case .presence:
            switch HKCategoryValuePresence(rawValue: value) {
            case .present: return "present"
            case .notPresent: return "not_present"
            default: return nil
            }
        case .bleeding:
            // Only bleeding during or after pregnancy (iOS 18) and after
            // menopause (27) take these.
            guard let bleeding = HKCategoryValueVaginalBleeding(rawValue: value) else {
                return nil
            }
            switch bleeding {
            case .unspecified: return "unspecified"
            case HKCategoryValueVaginalBleeding.none: return "none"
            case .light: return "light"
            case .medium: return "medium"
            case .heavy: return "heavy"
            @unknown default: return nil
            }
        case .cervicalMucus:
            switch HKCategoryValueCervicalMucusQuality(rawValue: value) {
            case .dry: return "dry"
            case .sticky: return "sticky"
            case .creamy: return "creamy"
            case .watery: return "watery"
            case .eggWhite: return "egg_white"
            default: return nil
            }
        case .contraceptive:
            switch HKCategoryValueContraceptive(rawValue: value) {
            case .unspecified: return "unspecified"
            case .implant: return "implant"
            case .injection: return "injection"
            case .intrauterineDevice: return "intrauterine_device"
            case .intravaginalRing: return "intravaginal_ring"
            case .oral: return "oral"
            case .patch: return "patch"
            default: return nil
            }
        case .menopausal:
            // Menopausal state came with iOS 27; before it there are none.
            if #available(iOS 27.0, *), let state = HKCategoryValueMenopausalState(rawValue: value) {
                switch state {
                case HKCategoryValueMenopausalState.none: return "none"
                case .perimenopause: return "perimenopause"
                case .menopause: return "menopause"
                default: return nil
                }
            }
            return nil
        case .ovulation:
            switch HKCategoryValueOvulationTestResult(rawValue: value) {
            case .negative: return "negative"
            case .luteinizingHormoneSurge: return "lh_surge"
            case .estrogenSurge: return "estrogen_surge"
            case .indeterminate: return "indeterminate"
            default: return nil
            }
        case .pregnancyTest:
            switch HKCategoryValuePregnancyTestResult(rawValue: value) {
            case .negative: return "negative"
            case .positive: return "positive"
            case .indeterminate: return "indeterminate"
            default: return nil
            }
        case .progesteroneTest:
            switch HKCategoryValueProgesteroneTestResult(rawValue: value) {
            case .negative: return "negative"
            case .positive: return "positive"
            case .indeterminate: return "indeterminate"
            default: return nil
            }
        case .standHour:
            switch HKCategoryValueAppleStandHour(rawValue: value) {
            case .stood: return "stood"
            case .idle: return "idle"
            default: return nil
            }
        case .lowCardioFitness:
            return HKCategoryValueLowCardioFitnessEvent(rawValue: value) == .lowFitness ? "low_fitness" : nil
        case .walkingSteadiness:
            switch HKCategoryValueAppleWalkingSteadinessEvent(rawValue: value) {
            case .initialLow: return "initial_low"
            case .initialVeryLow: return "initial_very_low"
            case .repeatLow: return "repeat_low"
            case .repeatVeryLow: return "repeat_very_low"
            default: return nil
            }
        case .environmentalAudio:
            return HKCategoryValueEnvironmentalAudioExposureEvent(rawValue: value) == .momentaryLimit
                ? "momentary_limit" : nil
        case .headphoneAudio:
            return HKCategoryValueHeadphoneAudioExposureEvent(rawValue: value) == .sevenDayLimit
                ? "seven_day_limit" : nil
        }
    }

    static func event(_ segment: HealthSleepSegment) -> HealthEvent {
        HealthEvent(id: segment.id, kind: .sleep, metric: "sleep", start: segment.start, end: segment.end,
                    data: ["stage": .text(segment.stage.rawValue)], source: segment.source)
    }

    static func event(_ workout: HKWorkout) -> HealthEvent {
        var data: [String: HealthValue] = [
            "activity": .text(activityName(workout.workoutActivityType)),
            "duration_min": .number((workout.duration / 60 * 10).rounded() / 10),
        ]
        if let energy = workout.statistics(for: HKQuantityType(.activeEnergyBurned))?.sumQuantity() {
            data["energy_kcal"] = .number(energy.doubleValue(for: .kilocalorie()).rounded())
        }
        let distances: [HKQuantityTypeIdentifier] = [.distanceWalkingRunning, .distanceCycling, .distanceSwimming]
        let meters = distances.compactMap { workout.statistics(for: HKQuantityType($0))?.sumQuantity()?.doubleValue(for: .meter()) }
            .reduce(0, +)
        if meters > 0 { data["distance_m"] = .number(meters.rounded()) }
        let heartRate = workout.statistics(for: HKQuantityType(.heartRate))
        let perMinute = HKUnit.count().unitDivided(by: .minute())
        if let average = heartRate?.averageQuantity() {
            data["avg_heart_rate"] = .number(average.doubleValue(for: perMinute).rounded())
        }
        if let maximum = heartRate?.maximumQuantity() {
            data["max_heart_rate"] = .number(maximum.doubleValue(for: perMinute).rounded())
        }
        return HealthEvent(id: workout.uuid.uuidString, kind: .workout, metric: "workout",
                           start: workout.startDate, end: workout.endDate, data: data,
                           source: workout.sourceRevision.source.name)
    }

    static func activityName(_ type: HKWorkoutActivityType) -> String {
        switch type {
        case .running: return "running"
        case .walking: return "walking"
        case .cycling: return "cycling"
        case .swimming: return "swimming"
        case .hiking: return "hiking"
        case .yoga: return "yoga"
        case .traditionalStrengthTraining: return "strength_training"
        case .functionalStrengthTraining: return "functional_strength_training"
        case .highIntensityIntervalTraining: return "hiit"
        case .elliptical: return "elliptical"
        case .rowing: return "rowing"
        case .stairClimbing: return "stair_climbing"
        case .cardioDance, .socialDance: return "dance"
        case .coreTraining: return "core_training"
        case .pilates: return "pilates"
        case .soccer: return "soccer"
        case .basketball: return "basketball"
        case .tennis: return "tennis"
        case .golf: return "golf"
        case .crossTraining: return "cross_training"
        case .mixedCardio: return "mixed_cardio"
        case .mindAndBody: return "mind_and_body"
        case .cooldown: return "cooldown"
        case .flexibility: return "flexibility"
        case .climbing: return "climbing"
        case .martialArts: return "martial_arts"
        case .boxing, .kickboxing: return "boxing"
        case .downhillSkiing, .crossCountrySkiing: return "skiing"
        case .snowboarding: return "snowboarding"
        case .paddleSports: return "paddling"
        case .surfingSports: return "surfing"
        case .wheelchairWalkPace, .wheelchairRunPace: return "wheelchair"
        case .badminton: return "badminton"
        case .tableTennis: return "table_tennis"
        case .pickleball: return "pickleball"
        case .squash: return "squash"
        case .racquetball: return "racquetball"
        case .volleyball: return "volleyball"
        case .baseball: return "baseball"
        case .softball: return "softball"
        case .hockey: return "hockey"
        case .lacrosse: return "lacrosse"
        case .rugby: return "rugby"
        case .handball: return "handball"
        case .cricket: return "cricket"
        case .americanFootball: return "american_football"
        case .australianFootball: return "australian_football"
        case .archery: return "archery"
        case .bowling: return "bowling"
        case .curling: return "curling"
        case .fencing: return "fencing"
        case .wrestling: return "wrestling"
        case .gymnastics: return "gymnastics"
        case .trackAndField: return "track_and_field"
        case .jumpRope: return "jump_rope"
        case .stepTraining: return "step_training"
        case .taiChi: return "tai_chi"
        case .barre: return "barre"
        case .discSports: return "disc_sports"
        case .fitnessGaming: return "fitness_gaming"
        case .play: return "play"
        case .preparationAndRecovery: return "preparation_and_recovery"
        case .handCycling: return "hand_cycling"
        case .sailing: return "sailing"
        case .skatingSports: return "skating"
        case .snowSports: return "snow_sports"
        case .equestrianSports: return "equestrian_sports"
        case .fishing: return "fishing"
        case .hunting: return "hunting"
        case .waterFitness: return "water_fitness"
        case .waterPolo: return "water_polo"
        case .waterSports: return "water_sports"
        case .underwaterDiving: return "underwater_diving"
        case .stairs: return "stairs"
        case .swimBikeRun: return "swim_bike_run"
        case .transition: return "transition"
        case .dance, .danceInspiredTraining: return "dance"
        case .mixedMetabolicCardioTraining: return "mixed_cardio"
        case .other: return "other"
        default: return "other_\(type.rawValue)"
        }
    }
}
