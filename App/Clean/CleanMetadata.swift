import CoreGraphics
import Foundation
import ImageIO

/// Made-up camera details that look like a normal phone or camera just took the picture.
/// Every field belongs together (lens, focal length, aperture and software all match the camera),
/// and there is never a location, owner name, serial number or anything from this Mac in them.
struct CleanCameraMetadata {
    let make: String
    let model: String
    let displayName: String
    let lens: String
    let software: String
    let fNumber: Double
    let exposure: Double
    let iso: Int
    let focal: Double
    let focal35: Int
    let dateString: String
    let offset: String
    let subsecond: String

    var exif: [CFString: Any] {
        [
            kCGImagePropertyExifDateTimeOriginal: dateString,
            kCGImagePropertyExifDateTimeDigitized: dateString,
            kCGImagePropertyExifOffsetTimeOriginal: offset,
            kCGImagePropertyExifOffsetTimeDigitized: offset,
            kCGImagePropertyExifSubsecTimeOriginal: subsecond,
            kCGImagePropertyExifSubsecTimeDigitized: subsecond,
            kCGImagePropertyExifExposureTime: exposure,
            kCGImagePropertyExifFNumber: fNumber,
            kCGImagePropertyExifISOSpeedRatings: [iso],
            kCGImagePropertyExifFocalLength: focal,
            kCGImagePropertyExifFocalLenIn35mmFilm: focal35,
            kCGImagePropertyExifLensModel: lens,
            kCGImagePropertyExifColorSpace: 1,
            kCGImagePropertyExifWhiteBalance: 0,
            kCGImagePropertyExifExposureProgram: 2,
            kCGImagePropertyExifMeteringMode: 5,
            kCGImagePropertyExifFlash: 16,
            kCGImagePropertyExifSceneCaptureType: 0
        ]
    }

    var tiff: [CFString: Any] {
        [
            kCGImagePropertyTIFFMake: make,
            kCGImagePropertyTIFFModel: model,
            kCGImagePropertyTIFFSoftware: software,
            kCGImagePropertyTIFFDateTime: dateString,
            kCGImagePropertyTIFFOrientation: 1,
            kCGImagePropertyTIFFResolutionUnit: 2,
            kCGImagePropertyTIFFXResolution: 72,
            kCGImagePropertyTIFFYResolution: 72
        ]
    }
}

enum CleanMetadata {
    private struct LensPreset {
        let name: String
        /// Each real focal length the lens can shoot, with its 35 mm equivalent.
        let focals: [(focal: Double, focal35: Int)]
        /// Apertures this lens actually has (never wider than the lens).
        let apertures: [Double]
    }

    private struct SoftwareRelease {
        let name: String
        let since: Date
    }

    private struct CameraProfile {
        let make: String
        let label: String
        let model: String
        let lenses: [LensPreset]
        let software: [SoftwareRelease]
        let exposures: [Double]
        let isos: [Int]
    }

    private static func day(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var parts = DateComponents()
        parts.year = year
        parts.month = month
        parts.day = day
        parts.hour = 12
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return cal.date(from: parts) ?? Date(timeIntervalSince1970: 0)
    }

    private static let profiles: [CameraProfile] = [
        .init(make: "Apple", label: "iPhone 15 Pro", model: "iPhone 15 Pro",
              lenses: [
                .init(name: "iPhone 15 Pro back triple camera 6.765mm f/1.78", focals: [(6.765, 24)], apertures: [1.78]),
                .init(name: "iPhone 15 Pro back camera 6.86mm f/1.78", focals: [(6.86, 24)], apertures: [1.78]),
                .init(name: "iPhone 15 Pro back ultra wide camera 2.22mm f/2.2", focals: [(2.22, 13)], apertures: [2.2]),
                .init(name: "iPhone 15 Pro back telephoto camera 15.66mm f/2.8", focals: [(15.66, 77)], apertures: [2.8])
              ],
              software: [.init(name: "17.5.1", since: day(2024, 5, 13)),
                         .init(name: "18.1", since: day(2024, 10, 28)),
                         .init(name: "18.3.2", since: day(2025, 3, 11))],
              exposures: [1.0 / 60, 1.0 / 120, 1.0 / 250, 1.0 / 500, 1.0 / 1000],
              isos: [50, 64, 80, 100, 125, 200, 320]),
        .init(make: "Apple", label: "iPhone 14", model: "iPhone 14",
              lenses: [
                .init(name: "iPhone 14 back dual wide camera 5.7mm f/1.5", focals: [(5.7, 26)], apertures: [1.5]),
                .init(name: "iPhone 14 back ultra wide camera 2.22mm f/2.4", focals: [(2.22, 13)], apertures: [2.4])
              ],
              software: [.init(name: "17.4.1", since: day(2024, 3, 21)),
                         .init(name: "17.6.1", since: day(2024, 8, 7)),
                         .init(name: "18.0.1", since: day(2024, 10, 3))],
              exposures: [1.0 / 60, 1.0 / 120, 1.0 / 200, 1.0 / 400, 1.0 / 800],
              isos: [50, 64, 80, 100, 160, 250]),
        .init(make: "Apple", label: "iPhone 16 Pro", model: "iPhone 16 Pro",
              lenses: [
                .init(name: "iPhone 16 Pro back triple camera 6.765mm f/1.78", focals: [(6.765, 24)], apertures: [1.78]),
                .init(name: "iPhone 16 Pro back camera 6.9mm f/1.78", focals: [(6.9, 24)], apertures: [1.78]),
                .init(name: "iPhone 16 Pro back ultra wide camera 2.22mm f/2.2", focals: [(2.22, 13)], apertures: [2.2]),
                .init(name: "iPhone 16 Pro back telephoto camera 15.66mm f/2.8", focals: [(15.66, 120)], apertures: [2.8])
              ],
              software: [.init(name: "18.2", since: day(2024, 12, 11)),
                         .init(name: "18.4", since: day(2025, 3, 31)),
                         .init(name: "18.5", since: day(2025, 5, 12))],
              exposures: [1.0 / 80, 1.0 / 125, 1.0 / 250, 1.0 / 500, 1.0 / 2000],
              isos: [50, 64, 80, 100, 125, 250]),
        .init(make: "samsung", label: "Samsung Galaxy S24 Ultra", model: "SM-S928B",
              lenses: [
                .init(name: "Samsung Galaxy S24 Ultra Rear Wide Camera", focals: [(6.3, 24)], apertures: [1.7]),
                .init(name: "Samsung Galaxy S24 Ultra Rear Ultra Wide Camera", focals: [(2.2, 13)], apertures: [2.2]),
                .init(name: "Samsung Galaxy S24 Ultra Rear Telephoto Camera", focals: [(7.9, 69)], apertures: [2.4]),
                .init(name: "Samsung Galaxy S24 Ultra Rear Periscope Camera", focals: [(18.6, 115)], apertures: [3.4])
              ],
              software: [.init(name: "S928BXXU2AXD1", since: day(2024, 4, 15)),
                         .init(name: "S928BXXU3AXH2", since: day(2024, 8, 20)),
                         .init(name: "S928BXXU4BXK1", since: day(2024, 11, 15))],
              exposures: [1.0 / 60, 1.0 / 120, 1.0 / 240, 1.0 / 500],
              isos: [50, 64, 80, 100, 160, 250]),
        .init(make: "Google", label: "Google Pixel 8 Pro", model: "Pixel 8 Pro",
              lenses: [
                .init(name: "Pixel 8 Pro back camera 6.9mm f/1.68", focals: [(6.9, 24)], apertures: [1.68]),
                .init(name: "Pixel 8 Pro back camera 2.0mm f/2.2", focals: [(2.0, 12)], apertures: [2.2]),
                .init(name: "Pixel 8 Pro back camera 18.0mm f/2.8", focals: [(18.0, 113)], apertures: [2.8])
              ],
              software: [.init(name: "AP2A.240805.005", since: day(2024, 8, 6)),
                         .init(name: "AP3A.241105.008", since: day(2024, 11, 6)),
                         .init(name: "BP1A.250305.020", since: day(2025, 3, 6))],
              exposures: [1.0 / 90, 1.0 / 120, 1.0 / 250, 1.0 / 600],
              isos: [50, 64, 80, 100, 125, 200]),
        .init(make: "SONY", label: "Sony A7 IV", model: "ILCE-7M4",
              lenses: [
                .init(name: "FE 35mm F1.8", focals: [(35, 35)], apertures: [1.8, 2.2, 2.8, 4.0, 5.6, 8.0]),
                .init(name: "FE 50mm F1.8", focals: [(50, 50)], apertures: [1.8, 2.2, 2.8, 4.0, 5.6, 8.0]),
                .init(name: "FE 24-70mm F2.8 GM II", focals: [(24, 24), (28, 28), (35, 35), (50, 50), (70, 70)],
                      apertures: [2.8, 4.0, 5.6, 8.0])
              ],
              software: [.init(name: "ILCE-7M4 v2.01", since: day(2024, 3, 1)),
                         .init(name: "ILCE-7M4 v3.00", since: day(2024, 10, 15)),
                         .init(name: "Capture One 23", since: day(2023, 11, 1))],
              exposures: [1.0 / 60, 1.0 / 125, 1.0 / 250, 1.0 / 500, 1.0 / 1000],
              isos: [100, 125, 200, 400, 800]),
        .init(make: "Canon", label: "Canon EOS R6 Mark II", model: "Canon EOS R6m2",
              lenses: [
                .init(name: "RF50mm F1.8 STM", focals: [(50, 50)], apertures: [1.8, 2.2, 2.8, 4.0, 5.6, 8.0]),
                .init(name: "RF24-105mm F4 L IS USM", focals: [(24, 24), (35, 35), (50, 50), (70, 70), (105, 105)],
                      apertures: [4.0, 5.6, 8.0])
              ],
              software: [.init(name: "Firmware Version 1.1.2", since: day(2023, 7, 1)),
                         .init(name: "Firmware Version 1.2.0", since: day(2024, 3, 1)),
                         .init(name: "Adobe Lightroom 13.2", since: day(2024, 2, 1))],
              exposures: [1.0 / 60, 1.0 / 160, 1.0 / 250, 1.0 / 400],
              isos: [100, 200, 400, 800, 1600]),
        .init(make: "FUJIFILM", label: "Fujifilm X-T5", model: "X-T5",
              lenses: [
                .init(name: "XF23mmF2 R WR", focals: [(23, 35)], apertures: [2.0, 2.8, 4.0, 5.6, 8.0]),
                .init(name: "XF35mmF1.4 R", focals: [(35, 53)], apertures: [1.4, 2.0, 2.8, 4.0, 5.6])
              ],
              software: [.init(name: "Digital Camera X-T5 Ver1.10", since: day(2023, 10, 1)),
                         .init(name: "Digital Camera X-T5 Ver2.01", since: day(2024, 4, 1))],
              exposures: [1.0 / 60, 1.0 / 125, 1.0 / 250, 1.0 / 500],
              isos: [125, 200, 320, 400, 800]),
        .init(make: "NIKON CORPORATION", label: "Nikon Z 6II", model: "NIKON Z 6_2",
              lenses: [
                .init(name: "NIKKOR Z 50mm f/1.8 S", focals: [(50, 50)], apertures: [1.8, 2.8, 4.0, 5.6, 8.0]),
                .init(name: "NIKKOR Z 24-70mm f/4 S", focals: [(24, 24), (35, 35), (50, 50), (70, 70)],
                      apertures: [4.0, 5.6, 8.0])
              ],
              software: [.init(name: "Ver.01.40", since: day(2024, 2, 1)),
                         .init(name: "Ver.01.62", since: day(2025, 1, 15))],
              exposures: [1.0 / 80, 1.0 / 125, 1.0 / 250, 1.0 / 500],
              isos: [100, 200, 400, 800])
    ]

    /// Timezone offsets a normal photo could have been taken in.
    private static let offsets = [-480, -420, -360, -300, -240, 0, 60, 120, 180, 240, 330, 480, 540, 600, 720]

    /// Makes one set of plausible details. `now` keeps tests stable; `seed` picks the same details twice.
    static func make(now: Date = Date(), seed: UInt64 = UInt64.random(in: UInt64.min...UInt64.max)) -> CleanCameraMetadata {
        var rng = SplitMix64(seed: seed)
        // Only pairs of camera and software that were already out within the time window are used.
        let earliestWindow = now.addingTimeInterval(-86400 * 540)
        var choices: [(CameraProfile, SoftwareRelease)] = []
        for profile in profiles {
            for sw in profile.software {
                let earliest = max(earliestWindow, sw.since.addingTimeInterval(86400 * 2))
                if earliest < now.addingTimeInterval(-60) { choices.append((profile, sw)) }
            }
        }
        let pair = choices.isEmpty ? (profiles[0], profiles[0].software[0]) : rng.pick(choices)
        let profile = pair.0, software = pair.1
        let earliest = max(earliestWindow, software.since.addingTimeInterval(86400 * 2))
        let span = max(0, now.addingTimeInterval(-60).timeIntervalSince(earliest))
        let taken = Date(timeIntervalSince1970: earliest.timeIntervalSince1970 + Double(rng.next() % UInt64(max(1, span))))

        let offsetMinutes = rng.pick(offsets)
        let tz = TimeZone(secondsFromGMT: offsetMinutes * 60) ?? .gmt
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: taken)
        let dateString = String(format: "%04d:%02d:%02d %02d:%02d:%02d",
                                c.year ?? 2025, c.month ?? 1, c.day ?? 1, c.hour ?? 12, c.minute ?? 0, c.second ?? 0)
        let sign = offsetMinutes < 0 ? "-" : "+"
        let absMinutes = abs(offsetMinutes)
        let offset = String(format: "%@%02d:%02d", sign, absMinutes / 60, absMinutes % 60)

        let lens = rng.pick(profile.lenses)
        let shot = rng.pick(lens.focals)
        return CleanCameraMetadata(make: profile.make, model: profile.model, displayName: profile.label,
                                   lens: lens.name, software: software.name,
                                   fNumber: rng.pick(lens.apertures),
                                   exposure: rng.pick(profile.exposures),
                                   iso: rng.pick(profile.isos),
                                   focal: shot.focal, focal35: shot.focal35,
                                   dateString: dateString, offset: offset,
                                   subsecond: String(format: "%03d", rng.next() % 1000))
    }
}
