//
//  HealthSyncModels.swift
//  Conduit
//
//  Health data for Hermes. The user turns on
//  sharing per category; Conduit reads Apple Health and sends it straight
//  to one Hermes profile on one dashboard, sealed end to end (see
//  HealthSyncCrypto for what that covers), never through the push relay. The notifier plugin keeps it for the read-only
//  `conduit_health` tool.
//
//  What leaves the phone by default is what Apple Health itself computes:
//  hourly and daily totals (iPhone and Watch merged by the user's source
//  priority), a summary per night of sleep, sleep stage segments and
//  workouts. Raw readings go only for categories where the user turns on
//  detailed readings.
//

import Foundation

/// A group of metrics the user shares or not, as one switch.
enum HealthCategory: String, CaseIterable, Identifiable, Codable {
    case activity
    case heart
    case sleep
    case workouts
    case body
    case vitals
    case fitness
    case mobility
    case cycle
    // Plugin 0.213.0+ (issue 3577).
    case symptoms
    case hearing
    case nutrition
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .activity: return AppLocalization.string("Activity", table: .phone)
        case .heart: return AppLocalization.string("Heart", table: .phone)
        case .sleep: return AppLocalization.string("Sleep", table: .phone)
        case .workouts: return AppLocalization.string("Workouts", table: .phone)
        case .body: return AppLocalization.string("Body measurements", table: .phone)
        case .vitals: return AppLocalization.string("Vitals", table: .phone)
        case .fitness: return AppLocalization.string("Fitness", table: .phone)
        case .mobility: return AppLocalization.string("Mobility", table: .phone)
        case .cycle: return AppLocalization.string("Cycle tracking", table: .phone)
        case .symptoms: return AppLocalization.string("Symptoms", table: .phone)
        case .hearing: return AppLocalization.string("Hearing", table: .phone)
        case .nutrition: return AppLocalization.string("Nutrition", table: .phone)
        case .other: return AppLocalization.string("Other data", table: .phone)
        }
    }

    var summary: String {
        switch self {
        case .activity: return AppLocalization.string("Steps, distance (walking, running, cycling, swimming, wheelchair, snow sports, paddling, rowing, skating), active and resting energy, exercise, move and stand time, stand hours, flights climbed, wheelchair pushes, swimming strokes, time in daylight, physical effort", table: .phone)
        case .heart: return AppLocalization.string("Heart rate, resting and walking heart rate, heart rate variability, heart rate recovery, AFib history, high, low and irregular rhythm notifications", table: .phone)
        case .sleep: return AppLocalization.string("Time asleep and in bed, sleep stages", table: .phone)
        case .workouts: return AppLocalization.string("Each workout: type, time, duration, energy, distance, heart rate", table: .phone)
        case .body: return AppLocalization.string("Weight, body fat, height, BMI, lean body mass, waist circumference", table: .phone)
        case .vitals: return AppLocalization.string("Blood oxygen, respiratory rate, blood pressure, body and sleeping wrist temperature, breathing disturbances, lung function, hypertension and sleep apnea notifications", table: .phone)
        case .fitness: return AppLocalization.string("Cardio fitness (VO2 max) and its notifications, walking speed, six-minute walk, running and cycling speed, power and form, cycling cadence and FTP, skiing, paddling and rowing speed, workout effort", table: .phone)
        case .mobility: return AppLocalization.string("Step length, double support time, walking asymmetry, stair speed, walking steadiness and its notifications", table: .phone)
        case .cycle: return AppLocalization.string("Each day of a period you log, with its flow; basal body temperature, cervical mucus, ovulation, pregnancy and progesterone tests, sexual activity, contraceptives, pregnancy, lactation, menopause, bleeding during or after pregnancy or after menopause, cycle notifications", table: .phone)
        case .symptoms: return AppLocalization.string("Each symptom you log, such as headache, fatigue or nausea, with how severe it was", table: .phone)
        case .hearing: return AppLocalization.string("Environmental and headphone audio levels, sound reduction, loud noise notifications", table: .phone)
        case .nutrition: return AppLocalization.string("What you log: energy, water, caffeine, protein, carbohydrates, fat, vitamins and minerals", table: .phone)
        case .other: return AppLocalization.string("Blood glucose, insulin, inhaler use, falls, alcohol, UV exposure, diving depth and water temperature, electrodermal activity, perfusion index, mindful sessions, handwashing, toothbrushing", table: .phone)
        }
    }

    var symbol: String {
        switch self {
        case .activity: return "figure.walk"
        case .heart: return "heart"
        case .sleep: return "bed.double"
        case .workouts: return "figure.run"
        case .body: return "scalemass"
        case .vitals: return "waveform.path.ecg"
        case .fitness: return "lungs"
        case .mobility: return "figure.walk.motion"
        case .cycle: return "drop"
        case .symptoms: return "thermometer.medium"
        case .hearing: return "ear"
        case .nutrition: return "fork.knife"
        case .other: return "square.grid.2x2"
        }
    }

    /// Whether raw readings exist to share for this category. Sleep,
    /// workouts, the days of a period and logged symptoms are always sent as
    /// their own events. Cycle tracking's basal body temperature goes as
    /// daily figures only.
    var hasDetailedReadings: Bool {
        switch self {
        case .sleep, .workouts, .cycle, .symptoms: return false
        default: return true
        }
    }

    var metrics: [HealthMetric] { HealthMetric.allCases.filter { $0.category == self } }

    /// The logged entries this category shares, each as its own event.
    var records: [HealthRecord] { HealthRecord.allCases.filter { $0.category == self } }
}

/// How a metric's buckets are computed: a sum (cumulative) or
/// min/avg/max (discrete). HealthKit refuses the wrong one for a type.
enum HealthAggregation {
    case sum
    case stats
}

/// A metric Conduit sends as hourly and daily buckets. The raw values and
/// units must match METRICS in the notifier's health_store.py.
enum HealthMetric: String, CaseIterable, Codable {
    case steps
    case distanceWalkingRunning = "distance_walking_running"
    case distanceCycling = "distance_cycling"
    case activeEnergy = "active_energy"
    case exerciseTime = "exercise_time"
    case standTime = "stand_time"
    case flightsClimbed = "flights_climbed"
    case heartRate = "heart_rate"
    case restingHeartRate = "resting_heart_rate"
    case walkingHeartRateAverage = "walking_heart_rate_average"
    case heartRateVariability = "heart_rate_variability"
    case oxygenSaturation = "oxygen_saturation"
    case respiratoryRate = "respiratory_rate"
    case bloodPressureSystolic = "blood_pressure_systolic"
    case bloodPressureDiastolic = "blood_pressure_diastolic"
    case wristTemperature = "wrist_temperature"
    case bodyMass = "body_mass"
    case bodyFatPercentage = "body_fat_percentage"
    case height
    case vo2Max = "vo2_max"
    case walkingSpeed = "walking_speed"
    case sixMinuteWalkDistance = "six_minute_walk_distance"
    // Plugin 0.208.0+ (issue 3459): sent only to a host that lists them.
    case basalEnergy = "basal_energy"
    case timeInDaylight = "time_in_daylight"
    case physicalEffort = "physical_effort"
    case runningSpeed = "running_speed"
    case runningStrideLength = "running_stride_length"
    case runningGroundContactTime = "running_ground_contact_time"
    case runningVerticalOscillation = "running_vertical_oscillation"
    case runningPower = "running_power"
    case walkingStepLength = "walking_step_length"
    case walkingDoubleSupport = "walking_double_support"
    case walkingAsymmetry = "walking_asymmetry"
    case stairAscentSpeed = "stair_ascent_speed"
    case stairDescentSpeed = "stair_descent_speed"
    case walkingSteadiness = "walking_steadiness"
    // Plugin 0.213.0+ (issue 3577): sent only to a host that lists them.
    case moveTime = "move_time"
    case distanceSwimming = "distance_swimming"
    case swimmingStrokes = "swimming_strokes"
    case distanceWheelchair = "distance_wheelchair"
    case pushCount = "push_count"
    case distanceDownhillSnowSports = "distance_downhill_snow_sports"
    case distanceCrossCountrySkiing = "distance_cross_country_skiing"
    case distancePaddleSports = "distance_paddle_sports"
    case distanceRowing = "distance_rowing"
    case distanceSkatingSports = "distance_skating_sports"
    case nikeFuel = "nike_fuel"
    case heartRateRecovery = "heart_rate_recovery"
    case afibBurden = "afib_burden"
    case heartRateVariabilityRmssd = "heart_rate_variability_rmssd"
    case bodyTemperature = "body_temperature"
    case sleepingBreathingDisturbances = "sleeping_breathing_disturbances"
    case forcedExpiratoryVolume1 = "forced_expiratory_volume_1"
    case forcedVitalCapacity = "forced_vital_capacity"
    case peakExpiratoryFlow = "peak_expiratory_flow"
    case bodyMassIndex = "body_mass_index"
    case leanBodyMass = "lean_body_mass"
    case waistCircumference = "waist_circumference"
    case cyclingSpeed = "cycling_speed"
    case cyclingPower = "cycling_power"
    case cyclingCadence = "cycling_cadence"
    case cyclingFtp = "cycling_ftp"
    case crossCountrySkiingSpeed = "cross_country_skiing_speed"
    case paddleSportsSpeed = "paddle_sports_speed"
    case rowingSpeed = "rowing_speed"
    case workoutEffort = "workout_effort"
    case estimatedWorkoutEffort = "estimated_workout_effort"
    case basalBodyTemperature = "basal_body_temperature"
    case environmentalAudioExposure = "environmental_audio_exposure"
    case headphoneAudioExposure = "headphone_audio_exposure"
    case environmentalSoundReduction = "environmental_sound_reduction"
    case bloodGlucose = "blood_glucose"
    case insulinDelivery = "insulin_delivery"
    case inhalerUsage = "inhaler_usage"
    case falls = "falls"
    case electrodermalActivity = "electrodermal_activity"
    case perfusionIndex = "perfusion_index"
    case bloodAlcohol = "blood_alcohol"
    case alcoholicDrinks = "alcoholic_drinks"
    case uvExposure = "uv_exposure"
    case underwaterDepth = "underwater_depth"
    case waterTemperature = "water_temperature"
    case dietaryEnergy = "dietary_energy"
    case dietaryWater = "dietary_water"
    case dietaryCaffeine = "dietary_caffeine"
    case dietaryProtein = "dietary_protein"
    case dietaryCarbohydrates = "dietary_carbohydrates"
    case dietarySugar = "dietary_sugar"
    case dietaryFiber = "dietary_fiber"
    case dietaryFat = "dietary_fat"
    case dietaryFatSaturated = "dietary_fat_saturated"
    case dietaryFatMonounsaturated = "dietary_fat_monounsaturated"
    case dietaryFatPolyunsaturated = "dietary_fat_polyunsaturated"
    case dietaryCholesterol = "dietary_cholesterol"
    case dietarySodium = "dietary_sodium"
    case dietaryPotassium = "dietary_potassium"
    case dietaryChloride = "dietary_chloride"
    case dietaryCalcium = "dietary_calcium"
    case dietaryIron = "dietary_iron"
    case dietaryMagnesium = "dietary_magnesium"
    case dietaryPhosphorus = "dietary_phosphorus"
    case dietaryZinc = "dietary_zinc"
    case dietaryCopper = "dietary_copper"
    case dietaryManganese = "dietary_manganese"
    case dietarySelenium = "dietary_selenium"
    case dietaryIodine = "dietary_iodine"
    case dietaryChromium = "dietary_chromium"
    case dietaryMolybdenum = "dietary_molybdenum"
    case dietaryVitaminA = "dietary_vitamin_a"
    case dietaryVitaminB6 = "dietary_vitamin_b6"
    case dietaryVitaminB12 = "dietary_vitamin_b12"
    case dietaryVitaminC = "dietary_vitamin_c"
    case dietaryVitaminD = "dietary_vitamin_d"
    case dietaryVitaminE = "dietary_vitamin_e"
    case dietaryVitaminK = "dietary_vitamin_k"
    case dietaryThiamin = "dietary_thiamin"
    case dietaryRiboflavin = "dietary_riboflavin"
    case dietaryNiacin = "dietary_niacin"
    case dietaryFolate = "dietary_folate"
    case dietaryBiotin = "dietary_biotin"
    case dietaryPantothenicAcid = "dietary_pantothenic_acid"

    /// What every plugin with health sync keeps: a host whose status lists
    /// no metrics (before 0.208.0) gets only these.
    static let keptByEveryHost: Set<HealthMetric> = [
        .steps, .distanceWalkingRunning, .distanceCycling, .activeEnergy, .exerciseTime, .standTime, .flightsClimbed,
        .heartRate, .restingHeartRate, .walkingHeartRateAverage, .heartRateVariability, .oxygenSaturation,
        .respiratoryRate, .bloodPressureSystolic, .bloodPressureDiastolic, .wristTemperature, .bodyMass,
        .bodyFatPercentage, .height, .vo2Max, .walkingSpeed, .sixMinuteWalkDistance,
    ]

    var category: HealthCategory {
        switch self {
        case .steps, .distanceWalkingRunning, .distanceCycling, .activeEnergy, .exerciseTime, .standTime, .flightsClimbed,
             .basalEnergy, .timeInDaylight, .physicalEffort:
            return .activity
        case .heartRate, .restingHeartRate, .walkingHeartRateAverage, .heartRateVariability:
            return .heart
        case .oxygenSaturation, .respiratoryRate, .bloodPressureSystolic, .bloodPressureDiastolic, .wristTemperature:
            return .vitals
        case .bodyMass, .bodyFatPercentage, .height:
            return .body
        case .vo2Max, .walkingSpeed, .sixMinuteWalkDistance, .runningSpeed, .runningStrideLength,
             .runningGroundContactTime, .runningVerticalOscillation, .runningPower:
            return .fitness
        case .walkingStepLength, .walkingDoubleSupport, .walkingAsymmetry, .stairAscentSpeed, .stairDescentSpeed,
             .walkingSteadiness:
            return .mobility
        case .moveTime, .distanceSwimming, .swimmingStrokes, .distanceWheelchair, .pushCount,
             .distanceDownhillSnowSports, .distanceCrossCountrySkiing, .distancePaddleSports, .distanceRowing,
             .distanceSkatingSports, .nikeFuel:
            return .activity
        case .heartRateRecovery, .afibBurden, .heartRateVariabilityRmssd:
            return .heart
        case .bodyTemperature, .sleepingBreathingDisturbances, .forcedExpiratoryVolume1, .forcedVitalCapacity,
             .peakExpiratoryFlow:
            return .vitals
        case .bodyMassIndex, .leanBodyMass, .waistCircumference:
            return .body
        case .cyclingSpeed, .cyclingPower, .cyclingCadence, .cyclingFtp, .crossCountrySkiingSpeed,
             .paddleSportsSpeed, .rowingSpeed, .workoutEffort, .estimatedWorkoutEffort:
            return .fitness
        case .basalBodyTemperature:
            return .cycle
        case .environmentalAudioExposure, .headphoneAudioExposure, .environmentalSoundReduction:
            return .hearing
        case .bloodGlucose, .insulinDelivery, .inhalerUsage, .falls, .electrodermalActivity, .perfusionIndex,
             .bloodAlcohol, .alcoholicDrinks, .uvExposure, .underwaterDepth, .waterTemperature:
            return .other
        case .dietaryEnergy, .dietaryWater, .dietaryCaffeine, .dietaryProtein, .dietaryCarbohydrates, .dietarySugar,
             .dietaryFiber, .dietaryFat, .dietaryFatSaturated, .dietaryFatMonounsaturated,
             .dietaryFatPolyunsaturated, .dietaryCholesterol, .dietarySodium, .dietaryPotassium, .dietaryChloride,
             .dietaryCalcium, .dietaryIron, .dietaryMagnesium, .dietaryPhosphorus, .dietaryZinc, .dietaryCopper,
             .dietaryManganese, .dietarySelenium, .dietaryIodine, .dietaryChromium, .dietaryMolybdenum,
             .dietaryVitaminA, .dietaryVitaminB6, .dietaryVitaminB12, .dietaryVitaminC, .dietaryVitaminD,
             .dietaryVitaminE, .dietaryVitaminK, .dietaryThiamin, .dietaryRiboflavin, .dietaryNiacin,
             .dietaryFolate, .dietaryBiotin, .dietaryPantothenicAcid:
            return .nutrition
        }
    }

    /// As health_store.py's METRICS says: totals for what adds up over a
    /// day, min/avg/max for the rest (physical effort is a rate).
    var aggregation: HealthAggregation {
        switch self {
        case .physicalEffort: return .stats
        case .insulinDelivery, .inhalerUsage, .falls, .alcoholicDrinks: return .sum
        default: return category == .activity || category == .nutrition ? .sum : .stats
        }
    }

    /// The unit the host stores, as health_store.py spells it.
    var unit: String {
        switch self {
        case .steps, .flightsClimbed: return "count"
        case .distanceWalkingRunning, .distanceCycling, .height, .sixMinuteWalkDistance, .runningStrideLength,
             .walkingStepLength: return "m"
        case .activeEnergy, .basalEnergy: return "kcal"
        case .exerciseTime, .standTime, .timeInDaylight: return "min"
        case .heartRate, .restingHeartRate, .walkingHeartRateAverage, .respiratoryRate: return "count/min"
        case .heartRateVariability, .runningGroundContactTime: return "ms"
        case .oxygenSaturation, .bodyFatPercentage, .walkingDoubleSupport, .walkingAsymmetry, .walkingSteadiness: return "%"
        case .bloodPressureSystolic, .bloodPressureDiastolic: return "mmHg"
        case .wristTemperature: return "degC"
        case .bodyMass: return "kg"
        case .vo2Max: return "mL/(kg*min)"
        case .walkingSpeed, .runningSpeed, .stairAscentSpeed, .stairDescentSpeed: return "m/s"
        case .physicalEffort: return "kcal/(hr*kg)"
        case .runningVerticalOscillation: return "cm"
        case .runningPower: return "W"
        case .moveTime: return "min"
        case .distanceSwimming, .distanceWheelchair, .distanceDownhillSnowSports, .distanceCrossCountrySkiing,
             .distancePaddleSports, .distanceRowing, .distanceSkatingSports, .waistCircumference, .underwaterDepth: return "m"
        case .swimmingStrokes, .pushCount, .nikeFuel, .sleepingBreathingDisturbances, .bodyMassIndex, .inhalerUsage,
             .falls, .alcoholicDrinks, .uvExposure: return "count"
        case .heartRateRecovery, .cyclingCadence: return "count/min"
        case .afibBurden, .perfusionIndex, .bloodAlcohol: return "%"
        case .heartRateVariabilityRmssd: return "ms"
        case .bodyTemperature, .basalBodyTemperature, .waterTemperature: return "degC"
        case .forcedExpiratoryVolume1, .forcedVitalCapacity: return "L"
        case .peakExpiratoryFlow: return "L/min"
        case .leanBodyMass: return "kg"
        case .cyclingSpeed, .crossCountrySkiingSpeed, .paddleSportsSpeed, .rowingSpeed: return "m/s"
        case .cyclingPower, .cyclingFtp: return "W"
        case .workoutEffort, .estimatedWorkoutEffort: return "score"
        case .environmentalAudioExposure, .headphoneAudioExposure, .environmentalSoundReduction: return "dBASPL"
        case .bloodGlucose: return "mg/dL"
        case .insulinDelivery: return "IU"
        case .electrodermalActivity: return "uS"
        case .dietaryEnergy: return "kcal"
        case .dietaryWater: return "mL"
        case .dietaryCaffeine, .dietaryCholesterol, .dietarySodium, .dietaryPotassium, .dietaryChloride,
             .dietaryCalcium, .dietaryIron, .dietaryMagnesium, .dietaryPhosphorus, .dietaryZinc, .dietaryCopper,
             .dietaryManganese, .dietaryVitaminB6, .dietaryVitaminC, .dietaryVitaminE, .dietaryThiamin,
             .dietaryRiboflavin, .dietaryNiacin, .dietaryPantothenicAcid: return "mg"
        case .dietaryProtein, .dietaryCarbohydrates, .dietarySugar, .dietaryFiber, .dietaryFat,
             .dietaryFatSaturated, .dietaryFatMonounsaturated, .dietaryFatPolyunsaturated: return "g"
        case .dietarySelenium, .dietaryIodine, .dietaryChromium, .dietaryMolybdenum, .dietaryVitaminA,
             .dietaryVitaminB12, .dietaryVitaminD, .dietaryVitaminK, .dietaryFolate, .dietaryBiotin: return "mcg"
        }
    }

    /// Hourly buckets are worth it where the hour says something (when the
    /// user moved, how their heart rate went); the rest is daily only.
    var hasHourlyBuckets: Bool {
        switch self {
        case .steps, .distanceWalkingRunning, .distanceCycling, .activeEnergy, .exerciseTime, .standTime,
             .flightsClimbed, .heartRate:
            return true
        default:
            return false
        }
    }
}

/// What a logged entry's value is: which of HealthKit's category values its
/// type takes, sent as the words health_store.py's RECORD_VALUES lists.
enum HealthRecordValues {
    /// The entry alone (a mindful session, a heart rate notification).
    case entryOnly
    case severity
    case appetite
    case presence
    case bleeding
    case cervicalMucus
    case contraceptive
    case menopausal
    case ovulation
    case pregnancyTest
    case progesteroneTest
    case standHour
    case lowCardioFitness
    case walkingSteadiness
    case environmentalAudio
    case headphoneAudio
}

/// Something Apple Health keeps as a logged entry rather than a number (a
/// symptom, a test result, a notification the Watch gave, a stand hour),
/// sent as a "record" event (plugin 0.213.0+, issue 3577) to a host whose
/// status lists it. The raw values must match RECORDS in the notifier's
/// health_store.py.
enum HealthRecord: String, CaseIterable, Codable {
    case abdominalCramps = "abdominal_cramps"
    case bloating = "bloating"
    case constipation = "constipation"
    case diarrhea = "diarrhea"
    case heartburn = "heartburn"
    case nausea = "nausea"
    case vomiting = "vomiting"
    case appetiteChanges = "appetite_changes"
    case chills = "chills"
    case dizziness = "dizziness"
    case fainting = "fainting"
    case fatigue = "fatigue"
    case fever = "fever"
    case generalizedBodyAche = "generalized_body_ache"
    case hotFlashes = "hot_flashes"
    case chestTightnessOrPain = "chest_tightness_or_pain"
    case coughing = "coughing"
    case rapidPoundingOrFlutteringHeartbeat = "rapid_pounding_or_fluttering_heartbeat"
    case shortnessOfBreath = "shortness_of_breath"
    case skippedHeartbeat = "skipped_heartbeat"
    case wheezing = "wheezing"
    case lowerBackPain = "lower_back_pain"
    case headache = "headache"
    case memoryLapse = "memory_lapse"
    case moodChanges = "mood_changes"
    case lossOfSmell = "loss_of_smell"
    case lossOfTaste = "loss_of_taste"
    case runnyNose = "runny_nose"
    case soreThroat = "sore_throat"
    case sinusCongestion = "sinus_congestion"
    case breastPain = "breast_pain"
    case pelvicPain = "pelvic_pain"
    case vaginalDryness = "vaginal_dryness"
    case acne = "acne"
    case drySkin = "dry_skin"
    case hairLoss = "hair_loss"
    case nightSweats = "night_sweats"
    case sleepChanges = "sleep_changes"
    case bladderIncontinence = "bladder_incontinence"
    case bleedingAfterMenopause = "bleeding_after_menopause"
    case bleedingAfterPregnancy = "bleeding_after_pregnancy"
    case bleedingDuringPregnancy = "bleeding_during_pregnancy"
    case cervicalMucusQuality = "cervical_mucus_quality"
    case contraceptive = "contraceptive"
    case infrequentMenstrualCycles = "infrequent_menstrual_cycles"
    case intermenstrualBleeding = "intermenstrual_bleeding"
    case irregularMenstrualCycles = "irregular_menstrual_cycles"
    case lactation = "lactation"
    case menopausalState = "menopausal_state"
    case ovulationTestResult = "ovulation_test_result"
    case persistentIntermenstrualBleeding = "persistent_intermenstrual_bleeding"
    case pregnancy = "pregnancy"
    case pregnancyTestResult = "pregnancy_test_result"
    case progesteroneTestResult = "progesterone_test_result"
    case prolongedMenstrualPeriods = "prolonged_menstrual_periods"
    case sexualActivity = "sexual_activity"
    case standHour = "stand_hour"
    case lowCardioFitnessEvent = "low_cardio_fitness_event"
    case walkingSteadinessEvent = "walking_steadiness_event"
    case highHeartRateEvent = "high_heart_rate_event"
    case lowHeartRateEvent = "low_heart_rate_event"
    case irregularHeartRhythmEvent = "irregular_heart_rhythm_event"
    case hypertensionEvent = "hypertension_event"
    case sleepApneaEvent = "sleep_apnea_event"
    case environmentalAudioExposureEvent = "environmental_audio_exposure_event"
    case headphoneAudioExposureEvent = "headphone_audio_exposure_event"
    case mindfulSession = "mindful_session"
    case handwashingEvent = "handwashing_event"
    case toothbrushingEvent = "toothbrushing_event"

    var category: HealthCategory {
        switch self {
        case .abdominalCramps, .bloating, .constipation, .diarrhea, .heartburn, .nausea, .vomiting,
             .appetiteChanges, .chills, .dizziness, .fainting, .fatigue, .fever, .generalizedBodyAche, .hotFlashes,
             .chestTightnessOrPain, .coughing, .rapidPoundingOrFlutteringHeartbeat, .shortnessOfBreath,
             .skippedHeartbeat, .wheezing, .lowerBackPain, .headache, .memoryLapse, .moodChanges, .lossOfSmell,
             .lossOfTaste, .runnyNose, .soreThroat, .sinusCongestion, .breastPain, .pelvicPain, .vaginalDryness,
             .acne, .drySkin, .hairLoss, .nightSweats, .sleepChanges, .bladderIncontinence:
            return .symptoms
        case .bleedingAfterMenopause, .bleedingAfterPregnancy, .bleedingDuringPregnancy, .cervicalMucusQuality,
             .contraceptive, .infrequentMenstrualCycles,
             .intermenstrualBleeding, .irregularMenstrualCycles, .lactation, .menopausalState, .ovulationTestResult,
             .persistentIntermenstrualBleeding, .pregnancy, .pregnancyTestResult, .progesteroneTestResult,
             .prolongedMenstrualPeriods, .sexualActivity:
            return .cycle
        case .standHour:
            return .activity
        case .lowCardioFitnessEvent:
            return .fitness
        case .walkingSteadinessEvent:
            return .mobility
        case .highHeartRateEvent, .lowHeartRateEvent, .irregularHeartRhythmEvent:
            return .heart
        case .hypertensionEvent, .sleepApneaEvent:
            return .vitals
        case .environmentalAudioExposureEvent, .headphoneAudioExposureEvent:
            return .hearing
        case .mindfulSession, .handwashingEvent, .toothbrushingEvent:
            return .other
        }
    }

    var values: HealthRecordValues {
        switch self {
        case .abdominalCramps, .bloating, .constipation, .diarrhea, .heartburn, .nausea, .vomiting, .chills,
             .dizziness, .fainting, .fatigue, .fever, .generalizedBodyAche, .hotFlashes, .chestTightnessOrPain,
             .coughing, .rapidPoundingOrFlutteringHeartbeat, .shortnessOfBreath, .skippedHeartbeat, .wheezing,
             .lowerBackPain, .headache, .memoryLapse, .lossOfSmell, .lossOfTaste, .runnyNose, .soreThroat,
             .sinusCongestion, .breastPain, .pelvicPain, .vaginalDryness, .acne, .drySkin, .hairLoss, .nightSweats,
             .bladderIncontinence: return .severity
        case .appetiteChanges: return .appetite
        case .moodChanges, .sleepChanges: return .presence
        case .bleedingAfterMenopause, .bleedingAfterPregnancy, .bleedingDuringPregnancy: return .bleeding
        case .cervicalMucusQuality: return .cervicalMucus
        case .contraceptive: return .contraceptive
        case .menopausalState: return .menopausal
        case .ovulationTestResult: return .ovulation
        case .pregnancyTestResult: return .pregnancyTest
        case .progesteroneTestResult: return .progesteroneTest
        case .standHour: return .standHour
        case .lowCardioFitnessEvent: return .lowCardioFitness
        case .walkingSteadinessEvent: return .walkingSteadiness
        case .environmentalAudioExposureEvent: return .environmentalAudio
        case .headphoneAudioExposureEvent: return .headphoneAudio
        default: return .entryOnly
        }
    }
}

/// How far back the first sync reaches. Eric's choice (2026-10-13):
/// 30 days by default, up to everything.
enum HealthHistoryDepth: String, CaseIterable, Identifiable, Codable {
    case days30
    case days90
    case year
    case all

    static let `default`: HealthHistoryDepth = .days30

    var id: String { rawValue }

    var title: String {
        switch self {
        case .days30: return AppLocalization.string("30 days")
        case .days90: return AppLocalization.string("90 days")
        case .year: return AppLocalization.string("1 year", table: .phone)
        case .all: return AppLocalization.string("All history", table: .phone)
        }
    }

    /// Days before today, or nil for everything Health keeps.
    var days: Int? {
        switch self {
        case .days30: return 30
        case .days90: return 90
        case .year: return 365
        case .all: return nil
        }
    }
}

/// Hourly buckets reach back this far at most; older history is daily.
enum HealthSyncLimits {
    /// How often a pass still running writes how far it got.
    static let progressWriteInterval: TimeInterval = 10
    static let hourlyHistoryDays = 30
    /// Recent days are recomputed on every pass: the Watch often syncs late.
    static let recomputedDays = 3
    /// Items per sealed batch: well under the host's 6,000, and small
    /// enough for the dashboard page's fetch.
    static let maxItemsPerBatch = 2_000
    /// A batch's JSON before sealing: sealed and base64url it is about 4/3
    /// of this, under every plugin's 4 MiB body limit with room for the
    /// envelope (notifier issue 1250). A bigger part is halved.
    static let maxBatchBytes = 2 * 1024 * 1024
    /// Days of history per backfill step.
    static let backfillChunkDays = 30
    /// The host refuses times before this (health_store.py's EARLIEST).
    static let hostEarliest = Date(timeIntervalSince1970: 946_684_800)
    /// The longest workout, sleep stage or reading the host keeps
    /// (health_store.py's _parse_event): one past it, or one that ends
    /// before it starts, stays on the iPhone (notifier issue 555).
    static let longestEvent: TimeInterval = 7 * 24 * 3600
    /// The longest logged entry it keeps (MAX_RECORD_DAYS): a pregnancy, a
    /// contraceptive or lactation runs for months, and may end ahead of now.
    static let longestRecord: TimeInterval = 3660 * 24 * 3600

    /// The first day history may start on: the first local midnight whose
    /// sleep window, which opens 12 hours before it, is not before
    /// `hostEarliest`.
    static func oldestDay(calendar: Calendar) -> Date {
        let noonBefore = hostEarliest.addingTimeInterval(12 * 3600)
        let midnight = calendar.startOfDay(for: noonBefore)
        return midnight >= noonBefore ? midnight : calendar.date(byAdding: .day, value: 1, to: midnight) ?? noonBefore
    }
    /// Raw readings per type per query page. A page starts one batch and
    /// fills it (deletions riding along can split it in two), so a long
    /// history of detailed readings takes as few uploads as it can
    /// (notifier issue 975).
    static let samplesPerQuery = maxItemsPerBatch
    /// The first wait after the host says it has taken enough uploads for
    /// now (429), doubling up to `longestBusyWait`: its window is a minute.
    static let firstBusyWait: TimeInterval = 2
    static let longestBusyWait: TimeInterval = 30
}

/// Where health data goes: one profile on one saved dashboard, fixed when
/// the user turns sharing on. Changing it means turning sharing off and on.
struct HealthSyncDestination: Codable, Equatable {
    var dashboardID: UUID
    var profile: String
    /// The dashboard's address when sharing was turned on, for display.
    var host: String
}

/// The user's choices, kept in UserDefaults (no health data in them).
struct HealthSyncPreferences: Codable, Equatable {
    var destination: HealthSyncDestination?
    var categories: Set<HealthCategory> = []
    var detailed: Set<HealthCategory> = []
    var history: HealthHistoryDepth = .default
    /// Live voice modes the user lets read this data on a call
    /// (`LiveVoiceModeName.storageID`). Optional so preferences saved
    /// before it still decode; nil is none.
    var voiceReaders: [String]?
    /// "Share with this host's other profiles": the host's other profiles
    /// paired with this iPhone read the data (a batch's `other_profiles`,
    /// plugin 0.194.0). Read `otherProfiles`.
    var otherProfilesChoice: Bool?

    var otherProfiles: Bool {
        get { otherProfilesChoice ?? false }
        set { otherProfilesChoice = newValue ? true : nil }
    }

    var isOn: Bool { destination != nil && !categories.isEmpty }

    /// Whether a live call on `mode` may read the shared data.
    func letsVoiceRead(_ mode: LiveVoiceModeName) -> Bool {
        isOn && (voiceReaders ?? []).contains(mode.storageID)
    }

    mutating func setVoiceRead(_ mode: LiveVoiceModeName, allowed: Bool) {
        var readers = Set(voiceReaders ?? [])
        if allowed { readers.insert(mode.storageID) } else { readers.remove(mode.storageID) }
        voiceReaders = readers.isEmpty ? nil : readers.sorted()
    }

    static let storageKey = "conduit.healthSync.preferences.v1"

    static func load(from defaults: UserDefaults = .standard) -> HealthSyncPreferences {
        guard let data = defaults.data(forKey: storageKey),
              let value = try? JSONDecoder().decode(HealthSyncPreferences.self, from: data) else {
            return HealthSyncPreferences()
        }
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// A deletion the user asked for while the host couldn't be reached: this
/// phone's data on that dashboard and profile, deleted on the next connect.
/// One may be owed on each of several dashboards.
struct HealthSyncPendingDeletion: Codable, Equatable {
    var dashboardID: UUID
    var profile: String
    var deviceID: String

    static let storageKey = "conduit.healthSync.pendingDeletions.v1"

    static func all(in defaults: UserDefaults = .standard) -> [HealthSyncPendingDeletion] {
        defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode([HealthSyncPendingDeletion].self, from: $0) } ?? []
    }

    /// The deletion owed on a dashboard, if any.
    static func owed(on dashboardID: UUID, in defaults: UserDefaults = .standard) -> HealthSyncPendingDeletion? {
        all(in: defaults).first { $0.dashboardID == dashboardID }
    }

    func save(to defaults: UserDefaults = .standard) {
        Self.store(Self.all(in: defaults).filter { $0 != self } + [self], in: defaults)
    }

    func clear(from defaults: UserDefaults = .standard) {
        Self.store(Self.all(in: defaults).filter { $0 != self }, in: defaults)
    }

    private static func store(_ deletions: [HealthSyncPendingDeletion], in defaults: UserDefaults) {
        guard !deletions.isEmpty else {
            defaults.removeObject(forKey: storageKey)
            return
        }
        guard let data = try? JSONEncoder().encode(deletions) else { return }
        defaults.set(data, forKey: storageKey)
    }
}

/// Why sharing is paused, in words the Health page shows.
enum HealthSyncPause: Codable, Equatable {
    /// The dashboard asked for sign-in; the next pass on screen catches up.
    case signInRequired
    /// The host's plugin doesn't serve health sync (missing or too old).
    case pluginMissing
    /// Another dashboard is in use; sharing waits for its own.
    case otherDashboard
    /// The profile turned the plugin off: how to turn it on (issue 1671).
    case pluginOff(String)
    /// The host refused a batch for a reason a retry won't fix.
    case refused(String)

    var message: String { message(managedBy: PluginUpdateAsk.managedBy) }

    /// The words for a destination whose host's plugin is kept up to date
    /// by `managedBy` (nil when the host doesn't manage it), which may not
    /// be the active dashboard's.
    func message(managedBy: String?) -> String {
        switch self {
        case .signInRequired:
            return AppLocalization.string("Paused: sign in to this dashboard again. Sharing catches up when you open Conduit.", table: .phone)
        case .pluginMissing:
            return PluginUpdateAsk.text(AppLocalization.string("Paused: update the Conduit plugin on this host to share health data.", table: .phone),
                                        lead: AppLocalization.string("Sharing is paused.", table: .phone), managedBy: managedBy)
        case .otherDashboard:
            return AppLocalization.string("Waiting: health data goes only to the dashboard it was turned on for. Switch back to it to sync.", table: .phone)
        case .pluginOff(let remedy):
            return AppLocalization.string("Paused: \(remedy)", table: .phone)
        case .refused(let detail):
            return AppLocalization.string("Paused: the host refused health data (\(detail)).", table: .phone)
        }
    }
}

/// What live voice calls read of the shared health data (or, under
/// `phoneStorageKey`, the calendar and phone status): when, which mode,
/// which kind of read. Never the values. Kept on this iPhone for a week and
/// shown in Settings > Health (Calendar & phone), since the phone makes
/// every voice read.
struct HealthVoiceReadLog: Codable, Equatable {
    struct Entry: Codable, Equatable, Identifiable {
        var at: Date
        /// `LiveVoiceModeName.storageID` (a display name in entries from
        /// before it was stored).
        var mode: String
        /// The tool's action ("sleep", "daily").
        var action: String
        /// Two reads can share a timestamp; not stored.
        var id = UUID()

        private enum CodingKeys: String, CodingKey { case at, mode, action }

        /// The mode's name in the reads list.
        var modeName: String {
            LiveVoiceModeName.all.first { $0.storageID == mode }?.displayName ?? mode
        }
    }

    var entries: [Entry] = []

    static let storageKey = "conduit.healthSync.voiceReads.v1"
    static let phoneStorageKey = "conduit.phoneSync.voiceReads.v1"
    /// Live voice calls' maps lookups (MapsVoiceTool), listed in Settings >
    /// Location beside the host's reads.
    static let locationStorageKey = "conduit.location.voiceReads.v1"
    static let keptFor: TimeInterval = 7 * 24 * 3600
    static let maximumEntries = 200

    static func load(key: String = storageKey, from defaults: UserDefaults = .standard,
                     now: Date = Date()) -> HealthVoiceReadLog {
        guard let data = defaults.data(forKey: key),
              var log = try? JSONDecoder().decode(HealthVoiceReadLog.self, from: data) else {
            return HealthVoiceReadLog()
        }
        let count = log.entries.count
        log.entries.removeAll { now.timeIntervalSince($0.at) > keptFor }
        if log.entries.count != count, let data = try? JSONEncoder().encode(log) {
            defaults.set(data, forKey: key)
        }
        return log
    }

    static func record(mode: LiveVoiceModeName, action: String, key: String = storageKey,
                       in defaults: UserDefaults = .standard, now: Date = Date()) {
        var log = load(key: key, from: defaults, now: now)
        log.entries.append(Entry(at: now, mode: mode.storageID, action: String(action.prefix(40))))
        if log.entries.count > maximumEntries { log.entries.removeFirst(log.entries.count - maximumEntries) }
        if let data = try? JSONEncoder().encode(log) { defaults.set(data, forKey: key) }
    }

    static func clear(key: String = storageKey, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
    }
}
