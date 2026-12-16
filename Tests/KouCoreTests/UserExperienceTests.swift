import Foundation
import XCTest
import KouCore

final class UserExperienceTests: XCTestCase {
    private let fnControl: ModifierFlags = [.fn, .control]
    private let down = KeyEventKind.keyDown(isAutorepeat: false)
    private let repeatDown = KeyEventKind.keyDown(isAutorepeat: true)
    private let trigger = ShortcutDecision(action: .trigger, consume: false)
    private let releaseStop = ShortcutDecision(action: .releaseStop, consume: false)
    private let consumedTrigger = ShortcutDecision(action: .trigger, consume: true)
    private let consumedStop = ShortcutDecision(action: .releaseStop, consume: true)
    private let consumed = ShortcutDecision(action: .none, consume: true)

    private let optionSpaceConfigurations: [(primary: ShortcutBinding, secondary: Bool)] = [
        (.optionSpace, false), (.optionSpace, true), (.fnControl, true),
    ]
    private let soloModifiers: [(binding: ShortcutBinding, key: UInt16, flag: ModifierFlags)] = [
        (.rightOption, 61, .option), (.rightCommand, 54, .command),
    ]

    // MARK: - Shortcuts

    func testShortcutPublicDefaultsAndKeyCodes() {
        let engine = ShortcutEngine()
        XCTAssertEqual(engine.primary, .fnControl)
        XCTAssertTrue(engine.secondaryOptionSpace)
        XCTAssertEqual(engine.mode, .smart)
        XCTAssertEqual(engine.holdThreshold, 0.45)
        XCTAssertEqual(engine.debounceInterval, 0.4)
        XCTAssertFalse(engine.hasHeldState)
        XCTAssertEqual(ShortcutDecision.pass, ShortcutDecision(action: .none, consume: false))
        XCTAssertEqual(ShortcutBinding.rightOptionKeyCode, 61)
        XCTAssertEqual(ShortcutBinding.rightCommandKeyCode, 54)
        XCTAssertEqual(ShortcutBinding.spaceKeyCode, 49)
        XCTAssertEqual(ShortcutBinding.escapeKeyCode, 53)
    }

    func testTriggerModesAndShortcutBindingsRoundTripThroughCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        XCTAssertEqual(TriggerMode.allCases.map(\.rawValue), ["smart", "toggle", "hold"])
        for mode in TriggerMode.allCases {
            let encoded = try encoder.encode(mode)
            XCTAssertEqual(try decoder.decode(String.self, from: encoded), mode.rawValue)
            XCTAssertEqual(try decoder.decode(TriggerMode.self, from: encoded), mode)
        }

        let bindings: [ShortcutBinding] = [
            .fnControl, .optionSpace, .rightOption, .rightCommand,
            .custom(keyCode: .max, modifiers: [.control, .shift]),
            .custom(keyCode: .max, modifiers: [.command, .shift]),
        ]
        XCTAssertEqual(Set(bindings).count, bindings.count)
        for binding in bindings {
            let encoded = try encoder.encode(binding)
            XCTAssertEqual(try decoder.decode(ShortcutBinding.self, from: encoded), binding)
        }

        let flags: [ModifierFlags] = [.fn, .control, .option, .command, .shift]
        XCTAssertEqual(flags.map(\.rawValue), [1, 2, 4, 8, 16])
        let combined = ModifierFlags(rawValue: 31)
        XCTAssertEqual(combined, [.fn, .control, .option, .command, .shift])
        XCTAssertEqual(try decoder.decode(ModifierFlags.self, from: encoder.encode(combined)), combined)
    }

    func testFnControlTriggersOnlyOnAnExactRisingEdge() {
        for mode in TriggerMode.allCases {
            var engine = ShortcutEngine(mode: mode)
            let mismatches: [ModifierFlags] = [
                [], .fn, .control, [.fn, .control, .option],
                [.fn, .control, .command], [.fn, .control, .shift],
            ]
            for flags in mismatches {
                assertEvent(.pass, &engine, .flagsChanged, modifiers: flags, at: 0)
                XCTAssertFalse(engine.hasHeldState)
            }
            assertEvent(.pass, &engine, down, key: 37, modifiers: fnControl, at: 0)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0)
            XCTAssertTrue(engine.hasHeldState)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 1, recording: true)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: .fn, at: 2)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 3)
        }
    }

    func testFnControlDebouncesAtBoundaryAndRequiresAnotherRisingEdge() {
        for mode in TriggerMode.allCases {
            var engine = ShortcutEngine(mode: mode)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: .control, at: 0.1)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 0.399)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 0.3995)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: .fn, at: 0.39975)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0.4)

            assertEvent(.pass, &engine, .flagsChanged, modifiers: [], at: 0.5)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 0.6)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 0.9)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: [], at: 1)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 1.1)
        }
    }

    func testFnControlReleaseUsesTheModeAndEitherRequiredModifier() {
        let cases: [(mode: TriggerMode, duration: Double, expected: ShortcutDecision)] = [
            (.smart, (0.45).nextDown, .pass),
            (.smart, 0.45, releaseStop),
            (.smart, 0.8, releaseStop),
            (.hold, 0.02, releaseStop),
            (.toggle, 0.02, .pass),
            (.toggle, 0.8, .pass),
        ]
        for (mode, duration, expected) in cases {
            for remaining in [ModifierFlags.fn, .control] {
                var engine = ShortcutEngine(mode: mode)
                assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0)
                assertEvent(expected, &engine, .flagsChanged, modifiers: remaining, at: duration, recording: true)
                assertEvent(.pass, &engine, .flagsChanged, modifiers: [], at: duration + 0.01, recording: true)
                XCTAssertFalse(engine.hasHeldState)
            }
        }
    }

    func testFnControlReleaseAfterASecondTriggerNeverStopsAgain() {
        for mode in TriggerMode.allCases {
            var engine = ShortcutEngine(mode: mode)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0)
            let firstRelease = mode == .hold ? releaseStop : ShortcutDecision.pass
            assertEvent(firstRelease, &engine, .flagsChanged, modifiers: .fn, at: 0.05, recording: true)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 1, recording: true)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: [], at: 2, recording: true)
            XCTAssertFalse(engine.hasHeldState)
        }
    }

    func testFnControlDoesNotTriggerOrStopWhileDisabled() {
        var engine = ShortcutEngine(mode: .hold)
        assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 0, enabled: false)
        assertEvent(.pass, &engine, .flagsChanged, modifiers: [], at: 0.2, enabled: false)
        assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 1)
        assertEvent(.pass, &engine, .flagsChanged, modifiers: [], at: 2, enabled: false, recording: true)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testOptionSpaceConsumesOnlyItsPressAndMatchingReleaseAndDebounces() {
        for (primary, secondary) in optionSpaceConfigurations {
            var engine = ShortcutEngine(primary: primary, secondaryOptionSpace: secondary, mode: .toggle)
            assertEvent(.pass, &engine, down, key: 49, at: 0)
            assertEvent(.pass, &engine, down, key: 49, modifiers: [.option, .shift], at: 0)
            assertEvent(.pass, &engine, .keyUp, key: 49, modifiers: .option, at: 0)
            assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0)
            XCTAssertTrue(engine.hasHeldState)
            assertEvent(.pass, &engine, .keyUp, key: 37, modifiers: .option, at: 0.02, recording: true)
            assertEvent(consumed, &engine, repeatDown, key: 49, modifiers: .option, at: 0.1, recording: true)
            assertEvent(consumed, &engine, .keyUp, key: 49, modifiers: .option, at: 0.2, recording: true)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .keyUp, key: 49, modifiers: .option, at: 0.21, recording: true)
            assertEvent(consumed, &engine, down, key: 49, modifiers: .option, at: 0.399, recording: true)
            assertEvent(consumed, &engine, .keyUp, key: 49, modifiers: .option, at: 0.3995, recording: true)
            assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0.4, recording: true)
            assertEvent(consumed, &engine, repeatDown, key: 49, modifiers: .option, at: 0.9, recording: true)
            assertEvent(consumed, &engine, .keyUp, key: 49, modifiers: .option, at: 1, recording: true)
            XCTAssertFalse(engine.hasHeldState)
        }
    }

    func testOptionSpacePassesThroughWhenSecondaryOrDictationIsDisabled() {
        var engine = ShortcutEngine(secondaryOptionSpace: false)
        assertEvent(.pass, &engine, down, key: 49, modifiers: .option, at: 0)
        assertEvent(.pass, &engine, repeatDown, key: 49, modifiers: .option, at: 0.1)
        assertEvent(.pass, &engine, .keyUp, key: 49, modifiers: .option, at: 0.2)
        XCTAssertFalse(engine.hasHeldState)

        engine.secondaryOptionSpace = true
        assertEvent(.pass, &engine, down, key: 49, modifiers: .option, at: 1, enabled: false)
        assertEvent(.pass, &engine, .keyUp, key: 49, modifiers: .option, at: 1.1, enabled: false)
        XCTAssertFalse(engine.hasHeldState)

        assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 2)
        assertEvent(consumed, &engine, .keyUp, key: 49, modifiers: .option, at: 3, enabled: false, recording: true)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testOptionSpaceReleaseViaKeyUpOrLiftingOption() {
        for (primary, secondary) in optionSpaceConfigurations {
            let cases: [(mode: TriggerMode, duration: Double, stops: Bool)] = [
                (.smart, (0.45).nextDown, false), (.smart, 0.45, true),
                (.hold, 0.01, true), (.toggle, 0.8, false),
            ]
            for (mode, duration, stops) in cases {
                for liftOptionFirst in [false, true] {
                    var engine = ShortcutEngine(primary: primary, secondaryOptionSpace: secondary, mode: mode)
                    assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0)
                    assertEvent(consumed, &engine, repeatDown, key: 49, modifiers: .option, at: duration / 2, recording: true)
                    if liftOptionFirst {
                        assertEvent(
                            stops ? releaseStop : .pass, &engine, .flagsChanged,
                            key: 61, at: duration, recording: true
                        )
                        XCTAssertTrue(engine.hasHeldState, "Space key-up still needs to be consumed")
                        assertEvent(consumed, &engine, .keyUp, key: 49, at: duration + 0.01, recording: true)
                    } else {
                        assertEvent(
                            stops ? consumedStop : consumed, &engine, .keyUp,
                            key: 49, modifiers: .option, at: duration, recording: true
                        )
                        assertEvent(.pass, &engine, .flagsChanged, key: 61, at: duration + 0.01, recording: true)
                    }
                    XCTAssertFalse(engine.hasHeldState)
                }
            }
        }
    }

    func testOptionSpaceReleaseAfterTriggeringWhileRecordingDoesNotStopAgain() {
        for (primary, secondary) in optionSpaceConfigurations {
            for mode in [TriggerMode.smart, .hold] {
                var engine = ShortcutEngine(primary: primary, secondaryOptionSpace: secondary, mode: mode)
                assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0, recording: true)
                assertEvent(.pass, &engine, .flagsChanged, key: 61, at: 0.5, recording: true)
                assertEvent(consumed, &engine, .keyUp, key: 49, at: 0.6, recording: true)
                assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 1, recording: true)
                assertEvent(consumed, &engine, .keyUp, key: 49, modifiers: .option, at: 2, recording: true)
                XCTAssertFalse(engine.hasHeldState)
            }
        }
    }

    func testSoloRightModifiersTriggerOnlyOnCleanReleaseBeforeDurationLimit() {
        for (binding, key, flag) in soloModifiers {
            for mode in TriggerMode.allCases {
                for duration in [(0.6).nextDown, 0.6, (0.6).nextUp, 2] {
                    var engine = ShortcutEngine(primary: binding, mode: mode)
                    assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 0)
                    XCTAssertTrue(engine.hasHeldState)
                    assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: duration)
                    assertEvent(
                        duration < 0.6 ? trigger : .pass, &engine, .flagsChanged,
                        key: key, at: duration
                    )
                    XCTAssertFalse(engine.hasHeldState)
                    assertEvent(.pass, &engine, .flagsChanged, key: key, at: duration + 1)
                }
            }
        }
    }

    func testSoloInterferenceOnlyCancelsTheTrackedTap() {
        for (binding, key, flag) in soloModifiers {
            var engine = ShortcutEngine(primary: binding)
            XCTAssertFalse(engine.isTrackingSoloModifier)
            engine.markSoloModifierDirty()
            XCTAssertFalse(engine.isTrackingSoloModifier)
            for (index, dirty) in [false, true, false].enumerated() {
                let start = Double(index)
                assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: start)
                XCTAssertTrue(engine.isTrackingSoloModifier)
                if dirty { engine.markSoloModifierDirty() }
                assertEvent(dirty ? .pass : trigger, &engine, .flagsChanged, key: key, at: start + 0.1)
                XCTAssertFalse(engine.isTrackingSoloModifier)
            }
        }
    }

    func testSoloRightModifiersRejectTypingEvenAfterTheOtherKeyIsReleased() {
        for (binding, key, flag) in soloModifiers {
            for mode in TriggerMode.allCases {
                for (otherKey, kind) in [(UInt16(37), down), (0, down), (49, repeatDown)] {
                    var engine = ShortcutEngine(primary: binding, secondaryOptionSpace: false, mode: mode)
                    assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 0)
                    assertEvent(.pass, &engine, kind, key: otherKey, modifiers: flag, at: 0.05)
                    assertEvent(.pass, &engine, .keyUp, key: otherKey, modifiers: flag, at: 0.1)
                    assertEvent(.pass, &engine, .flagsChanged, key: key, at: 0.2)
                    XCTAssertFalse(engine.hasHeldState)

                    assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 0.3)
                    assertEvent(trigger, &engine, .flagsChanged, key: key, at: 0.4)
                }
            }
        }
    }

    func testSoloRightModifiersRejectExtraModifiersInEitherPressOrder() {
        for (binding, key, flag) in soloModifiers {
            let extraModifiers: [(key: UInt16, flag: ModifierFlags)] = [
                (63, .fn), (59, .control), (56, .shift),
                (61, .option), (54, .command),
            ]
            for (extraKey, extraFlag) in extraModifiers where extraFlag != flag {
                var engine = ShortcutEngine(primary: binding)
                let both = flag.union(extraFlag)
                assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 0)
                assertEvent(.pass, &engine, .flagsChanged, key: extraKey, modifiers: both, at: 0.05)
                assertEvent(.pass, &engine, .flagsChanged, key: extraKey, modifiers: flag, at: 0.1)
                assertEvent(.pass, &engine, .flagsChanged, key: key, at: 0.2)
                XCTAssertFalse(engine.hasHeldState)

                assertEvent(.pass, &engine, .flagsChanged, key: extraKey, modifiers: extraFlag, at: 1)
                assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: both, at: 1.05)
                assertEvent(.pass, &engine, .flagsChanged, key: extraKey, modifiers: flag, at: 1.1)
                assertEvent(.pass, &engine, .flagsChanged, key: key, at: 1.2)
                XCTAssertFalse(engine.hasHeldState)
            }
        }
    }

    func testSoloRightModifiersDistinguishTheLeftSideAndDebounceFromRelease() {
        for (binding, rightKey, flag) in soloModifiers {
            var engine = ShortcutEngine(primary: binding)
            let leftKey: UInt16 = binding == .rightOption ? 58 : 55
            assertEvent(.pass, &engine, .flagsChanged, key: leftKey, modifiers: flag, at: -1)
            assertEvent(.pass, &engine, .flagsChanged, key: leftKey, at: -0.5)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .flagsChanged, key: rightKey, modifiers: flag, at: -0.1)
            assertEvent(trigger, &engine, .flagsChanged, key: rightKey, at: 0)
            assertEvent(.pass, &engine, .flagsChanged, key: rightKey, modifiers: flag, at: 0.25)
            assertEvent(.pass, &engine, .flagsChanged, key: rightKey, at: (0.4).nextDown)
            assertEvent(.pass, &engine, .flagsChanged, key: rightKey, modifiers: flag, at: (0.4).nextDown)
            assertEvent(trigger, &engine, .flagsChanged, key: rightKey, at: 0.4)
            assertEvent(.pass, &engine, .flagsChanged, key: rightKey, modifiers: flag, at: 1, enabled: false)
            assertEvent(.pass, &engine, .flagsChanged, key: rightKey, at: 1.1, enabled: false)
            XCTAssertFalse(engine.hasHeldState)
        }
    }

    func testSecondaryOptionSpaceCanReleaseRightOptionBeforeSpaceWithoutBlockingTheNextSoloTap() {
        var engine = ShortcutEngine(primary: .rightOption, mode: .hold)
        assertEvent(.pass, &engine, .flagsChanged, key: 61, modifiers: .option, at: 0)
        assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0.1)
        assertEvent(releaseStop, &engine, .flagsChanged, key: 61, at: 0.2, recording: true)
        assertEvent(consumed, &engine, .keyUp, key: 49, at: 0.3)
        XCTAssertFalse(engine.hasHeldState)

        assertEvent(.pass, &engine, .flagsChanged, key: 61, modifiers: .option, at: 1)
        assertEvent(trigger, &engine, .flagsChanged, key: 61, at: 1.1)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testReleasingDebouncedCustomShortcutDoesNotEndAnOptionSpaceHold() {
        var engine = ShortcutEngine(primary: .custom(keyCode: 37, modifiers: .option), mode: .hold)
        assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0)
        assertEvent(consumed, &engine, down, key: 37, modifiers: .option, at: 0.1, recording: true)
        assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: .option, at: 0.2, recording: true)
        assertEvent(consumedStop, &engine, .keyUp, key: 49, modifiers: .option, at: 0.3, recording: true)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testCustomShortcutRequiresExactModifiersAndConsumesOnlyMatchingKeyUp() {
        let required: ModifierFlags = [.control, .shift]
        let mismatches: [ModifierFlags] = [[], .control, .shift, [.control, .shift, .command]]
        var engine = ShortcutEngine(primary: .custom(keyCode: 37, modifiers: required), mode: .toggle)
        for flags in mismatches {
            assertEvent(.pass, &engine, down, key: 37, modifiers: flags, at: 0)
            assertEvent(.pass, &engine, .keyUp, key: 37, modifiers: flags, at: 0)
        }
        assertEvent(.pass, &engine, down, key: 38, modifiers: required, at: 0)
        assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 0)
        assertEvent(.pass, &engine, .keyUp, key: 38, modifiers: required, at: 0.1)
        assertEvent(consumed, &engine, repeatDown, key: 37, modifiers: required, at: 0.2)
        assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: required, at: 0.3)
        assertEvent(.pass, &engine, .keyUp, key: 37, modifiers: required, at: 0.31)
        assertEvent(consumed, &engine, down, key: 37, modifiers: required, at: 0.399)
        assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: required, at: 0.3995)
        assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 0.4)
        assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: required, at: 0.5)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testCustomShortcutReleaseViaKeyUpOrLiftingEitherRequiredModifier() {
        let required: ModifierFlags = [.control, .shift]
        let cases: [(mode: TriggerMode, duration: Double, stops: Bool)] = [
            (.smart, (0.45).nextDown, false), (.smart, 0.45, true),
            (.hold, 0.02, true), (.toggle, 0.9, false),
        ]
        let remainingModifiers: [ModifierFlags?] = [nil, .control, .shift]
        for (mode, duration, stops) in cases {
            for remaining in remainingModifiers {
                var engine = ShortcutEngine(primary: .custom(keyCode: 37, modifiers: required), mode: mode)
                assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 0)
                assertEvent(consumed, &engine, repeatDown, key: 37, modifiers: required, at: duration / 4, recording: true)
                assertEvent(
                    .pass, &engine, .flagsChanged, key: 54,
                    modifiers: [.control, .shift, .command], at: duration / 2, recording: true
                )
                if let remaining {
                    assertEvent(
                        stops ? releaseStop : .pass, &engine, .flagsChanged,
                        modifiers: remaining, at: duration, recording: true
                    )
                    assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: remaining, at: duration + 0.1, recording: true)
                } else {
                    assertEvent(
                        stops ? consumedStop : consumed, &engine, .keyUp,
                        key: 37, modifiers: required, at: duration, recording: true
                    )
                    assertEvent(.pass, &engine, .flagsChanged, at: duration + 0.1, recording: true)
                }
                XCTAssertFalse(engine.hasHeldState)
            }
        }
    }

    func testUnmodifiedFunctionKeyHoldWaitsForKeyUp() {
        var engine = ShortcutEngine(primary: .custom(keyCode: 122, modifiers: []), mode: .hold)
        assertEvent(.pass, &engine, down, key: 122, modifiers: .command, at: 0)
        assertEvent(consumedTrigger, &engine, down, key: 122, at: 0)
        assertEvent(.pass, &engine, .flagsChanged, key: 54, modifiers: .command, at: 0.05, recording: true)
        assertEvent(.pass, &engine, .flagsChanged, key: 54, at: 0.1, recording: true)
        engine.syncModifierState([])
        assertEvent(consumedStop, &engine, .keyUp, key: 122, at: 0.2, recording: true)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testCustomTimingOverridesAndReleaseOfPressThatStopsAnActiveRecording() {
        let required: ModifierFlags = [.command, .shift]
        var engine = ShortcutEngine(
            primary: .custom(keyCode: 37, modifiers: required),
            holdThreshold: 0.25, debounceInterval: 0.5
        )
        assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 0)
        assertEvent(consumedStop, &engine, .keyUp, key: 37, modifiers: required, at: 0.25, recording: true)
        assertEvent(consumed, &engine, down, key: 37, modifiers: required, at: (0.5).nextDown)
        assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: required, at: (0.5).nextDown)
        assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 0.5, recording: true)
        assertEvent(.pass, &engine, .flagsChanged, modifiers: .shift, at: 1, recording: true)
        assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: .shift, at: 1.1, recording: true)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testEscapeCancellationRequiresAnEnabledCancellableSessionAndNoModifiers() {
        let cancel = ShortcutDecision(action: .cancel, consume: true)
        let modified: [ModifierFlags] = [.fn, .control, .option, .command, .shift, [.option, .shift]]
        var engine = ShortcutEngine()
        for recording in [false, true] {
            assertEvent(cancel, &engine, down, key: 53, at: 0, recording: recording, canCancel: true)
            assertEvent(consumed, &engine, repeatDown, key: 53, at: 0.1, recording: recording, canCancel: true)
            assertEvent(.pass, &engine, .keyUp, key: 53, at: 0.2, recording: recording, canCancel: true)
        }
        for kind in [down, repeatDown] {
            assertEvent(.pass, &engine, kind, key: 53, at: 1, recording: true, canCancel: false)
            assertEvent(.pass, &engine, kind, key: 53, at: 1, enabled: false, recording: true, canCancel: true)
            for flags in modified {
                assertEvent(.pass, &engine, kind, key: 53, modifiers: flags, at: 1, recording: true, canCancel: true)
            }
        }
        XCTAssertFalse(engine.hasHeldState)
    }

    func testEscapeCancelsPendingOptionSpaceReleaseStop() {
        var engine = ShortcutEngine(primary: .optionSpace, mode: .hold)
        assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0)
        // The bare Escape arrives before the event tap sees Option's release.
        let cancel = ShortcutDecision(action: .cancel, consume: true)
        assertEvent(cancel, &engine, down, key: 53, at: 0.1, recording: true, canCancel: true)
        assertEvent(consumed, &engine, .keyUp, key: 49, at: 0.2, recording: true)
        XCTAssertFalse(engine.hasHeldState)
    }

    func testResetClearsFnControlWithoutBypassingDebounce() {
        var engine = ShortcutEngine(mode: .hold)
        assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0)
        engine.resetHeldState()
        engine.resetHeldState()
        XCTAssertFalse(engine.hasHeldState)
        assertEvent(.pass, &engine, .flagsChanged, at: 0.1, recording: true)
        assertEvent(.pass, &engine, .flagsChanged, modifiers: fnControl, at: 0.2)
        engine.resetHeldState()
        assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0.4)
    }

    func testResetClearsPendingKeyUpsAndSoloPresses() {
        let bindings: [(binding: ShortcutBinding, key: UInt16, flags: ModifierFlags)] = [
            (.optionSpace, 49, .option),
            (.custom(keyCode: 37, modifiers: .shift), 37, .shift),
        ]
        for (binding, key, flags) in bindings {
            var engine = ShortcutEngine(primary: binding, mode: .hold)
            assertEvent(consumedTrigger, &engine, down, key: key, modifiers: flags, at: 0)
            engine.resetHeldState()
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .keyUp, key: key, at: 1, recording: true)
            assertEvent(consumedTrigger, &engine, down, key: key, modifiers: flags, at: 2)
        }
        for (binding, key, flag) in soloModifiers {
            var engine = ShortcutEngine(primary: binding)
            assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 0)
            XCTAssertTrue(engine.isTrackingSoloModifier)
            engine.resetHeldState()
            XCTAssertFalse(engine.isTrackingSoloModifier)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .flagsChanged, key: key, at: 0.1)
        }
    }

    func testModifierSyncClearsStaleFnControlAndSoloPresses() {
        for remaining in [ModifierFlags.fn, .control] {
            var engine = ShortcutEngine(mode: .hold)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 0)
            engine.syncModifierState(fnControl)
            XCTAssertTrue(engine.hasHeldState)
            engine.syncModifierState(remaining)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .flagsChanged, modifiers: remaining, at: 0.5, recording: true)
            assertEvent(trigger, &engine, .flagsChanged, modifiers: fnControl, at: 1)
        }
        for (binding, key, flag) in soloModifiers {
            var engine = ShortcutEngine(primary: binding)
            assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 0)
            engine.syncModifierState(flag)
            XCTAssertTrue(engine.isTrackingSoloModifier)
            XCTAssertTrue(engine.hasHeldState)
            engine.syncModifierState([])
            XCTAssertFalse(engine.isTrackingSoloModifier)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .flagsChanged, key: key, at: 0.1)
            assertEvent(.pass, &engine, .flagsChanged, key: key, modifiers: flag, at: 1)
            assertEvent(trigger, &engine, .flagsChanged, key: key, at: 1.2)
        }
    }

    func testModifierSyncClearsStaleOptionSpaceHoldWhenOptionIsMissing() {
        for (primary, secondary) in optionSpaceConfigurations {
            var engine = ShortcutEngine(primary: primary, secondaryOptionSpace: secondary, mode: .hold)
            assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 0)

            var stillHeld = engine
            let extraModifiers: ModifierFlags = [.option, .shift]
            stillHeld.syncModifierState(extraModifiers)
            assertEvent(consumedStop, &stillHeld, .keyUp, key: 49, modifiers: extraModifiers, at: 0.1, recording: true)

            engine.syncModifierState(.shift)
            assertEvent(consumed, &engine, .keyUp, key: 49, modifiers: .shift, at: 0.1, recording: true)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .keyUp, key: 49, modifiers: .shift, at: 0.2, recording: true)
            assertEvent(consumedTrigger, &engine, down, key: 49, modifiers: .option, at: 1)
            assertEvent(consumedStop, &engine, .keyUp, key: 49, modifiers: .option, at: 1.1, recording: true)
        }
    }

    func testModifierSyncClearsStaleCustomHoldWhenEitherRequiredModifierIsMissing() {
        let required: ModifierFlags = [.control, .shift]
        for remaining in [ModifierFlags.control, .shift] {
            var engine = ShortcutEngine(primary: .custom(keyCode: 37, modifiers: required), mode: .hold)
            assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 0)

            var stillHeld = engine
            let extraModifiers = required.union(.command)
            stillHeld.syncModifierState(extraModifiers)
            assertEvent(consumedStop, &stillHeld, .keyUp, key: 37, modifiers: extraModifiers, at: 0.1, recording: true)

            engine.syncModifierState(remaining)
            assertEvent(consumed, &engine, .keyUp, key: 37, modifiers: remaining, at: 0.1, recording: true)
            XCTAssertFalse(engine.hasHeldState)
            assertEvent(.pass, &engine, .keyUp, key: 37, modifiers: remaining, at: 0.2, recording: true)
            assertEvent(consumedTrigger, &engine, down, key: 37, modifiers: required, at: 1)
            assertEvent(consumedStop, &engine, .keyUp, key: 37, modifiers: required, at: 1.1, recording: true)
        }
    }

    func testHardwareSyncRetiresMissedKeyUpsOnlyAfterPhysicalRelease() {
        let shortcuts: [(ShortcutBinding, UInt16, ModifierFlags)] = [
            (.optionSpace, 49, .option), (.custom(keyCode: 37, modifiers: .shift), 37, .shift),
        ]
        for (binding, key, flags) in shortcuts {
            for remaining in [flags, []] {
                var engine = ShortcutEngine(primary: binding, mode: .hold)
                assertEvent(consumedTrigger, &engine, down, key: key, modifiers: flags, at: 0)
                engine.syncHardwareState(modifiers: remaining) { $0 == key }
                XCTAssertTrue(engine.hasHeldState)

                // A delivered key-up must still be consumed even if the modifier was lifted first.
                var delivered = engine
                assertEvent(remaining.isEmpty ? consumed : consumedStop, &delivered, .keyUp,
                            key: key, modifiers: remaining, at: 1, recording: true)
                XCTAssertFalse(delivered.hasHeldState)

                engine.syncHardwareState(modifiers: remaining) { _ in false }
                XCTAssertFalse(engine.hasHeldState, "A missed key-up must let the reconcile timer stop")
                assertEvent(.pass, &engine, .keyUp, key: key, modifiers: remaining, at: 2, recording: true)
            }
        }
    }

    func testKeyDownInterferenceRequiresAFiniteAgeInsideTheHold() {
        let elapsed = 0.5
        for age in [0, 0.25, elapsed.nextDown] {
            XCTAssertTrue(ShortcutEngine.didKeyDownInterfere(sinceLastKeyDown: age, holdElapsed: elapsed))
        }
        for age in [elapsed, elapsed.nextUp, -0.1, .nan, .infinity, -.infinity] {
            XCTAssertFalse(ShortcutEngine.didKeyDownInterfere(sinceLastKeyDown: age, holdElapsed: elapsed))
        }
        for invalid in [0.0, -0.1, Double.nan, .infinity, -.infinity] {
            XCTAssertFalse(ShortcutEngine.didKeyDownInterfere(sinceLastKeyDown: 0, holdElapsed: invalid))
        }
    }

    // MARK: - Hotkey registration

    func testHotKeyPlannerRequiresAnActiveMonitorAndHandler() {
        let states = [
            (started: false, active: true, suspended: false, handler: true, available: false),
            (true, false, false, true, true),
            (true, true, true, true, true),
            (true, true, false, false, false),
        ]
        for (started, active, suspended, handler, available) in states {
            for primary in [ShortcutBinding.optionSpace, .custom(keyCode: 37, modifiers: .command)] {
                let desired = HotKeyPlanner.desiredSlots(
                    started: started, active: active, suspendedForRecorder: suspended, handlerInstalled: handler,
                    primary: primary, secondaryOptionSpace: true, canCancel: true
                )
                XCTAssertTrue(desired.isEmpty)
                // A stale registration cannot compensate for a missing handler.
                for registered in [Set<HotKeySlotID>(), [.primary]] {
                    let result = HotKeyPlanner.evaluateAvailability(
                        started: started, active: active, suspendedForRecorder: suspended, handlerInstalled: handler,
                        hasGlobalFlagsMonitor: true, primary: primary, desired: desired, registered: registered
                    )
                    XCTAssertEqual(result.primaryAvailable, available)
                    XCTAssertTrue(result.failedSlots.isEmpty)
                }
            }
        }
    }

    func testHotKeySlotsRespectBindingAndCancellation() {
        let space = HotKeySlotSpec(keyCode: 49, modifiers: .option)
        let escape = HotKeySlotSpec(keyCode: 53, modifiers: [])
        func slots(_ primary: ShortcutBinding, secondary: Bool, cancel: Bool) -> [HotKeySlotID: HotKeySlotSpec] {
            HotKeyPlanner.desiredSlots(
                started: true, active: true, suspendedForRecorder: false, handlerInstalled: true,
                primary: primary, secondaryOptionSpace: secondary, canCancel: cancel
            )
        }
        XCTAssertEqual(slots(.optionSpace, secondary: true, cancel: true), [.primary: space, .escape: escape])
        XCTAssertEqual(slots(.optionSpace, secondary: false, cancel: false), [.primary: space])
        let custom = ShortcutBinding.custom(keyCode: 37, modifiers: [.fn, .shift, .command])
        XCTAssertEqual(slots(custom, secondary: true, cancel: true), [
            .primary: HotKeySlotSpec(keyCode: 37, modifiers: [.shift, .command]),
            .secondary: space, .escape: escape,
        ])
        for primary in [ShortcutBinding.fnControl, .rightOption, .rightCommand] {
            XCTAssertEqual(slots(primary, secondary: false, cancel: false), [:])
            let desired = slots(primary, secondary: true, cancel: false)
            XCTAssertEqual(desired, [.secondary: space])
            for monitored in [true, false] {
                let result = HotKeyPlanner.evaluateAvailability(
                    started: true, active: true, suspendedForRecorder: false, handlerInstalled: true,
                    hasGlobalFlagsMonitor: monitored, primary: primary, desired: desired, registered: []
                )
                XCTAssertEqual(result.primaryAvailable, monitored)
                XCTAssertEqual(result.failedSlots, [.secondary])
            }
        }
    }

    func testHotKeyAvailabilityReportsEachMissingRegistration() {
        for primary in [ShortcutBinding.optionSpace, .custom(keyCode: 37, modifiers: .command)] {
            let desired = HotKeyPlanner.desiredSlots(
                started: true, active: true, suspendedForRecorder: false, handlerInstalled: true,
                primary: primary, secondaryOptionSpace: true, canCancel: true
            )
            let all = Set(desired.keys)
            for failed in [Set<HotKeySlotID>(), all] + all.map({ Set([$0]) }) {
                let result = HotKeyPlanner.evaluateAvailability(
                    started: true, active: true, suspendedForRecorder: false, handlerInstalled: true,
                    hasGlobalFlagsMonitor: false, primary: primary, desired: desired, registered: all.subtracting(failed)
                )
                XCTAssertEqual(result.primaryAvailable, !failed.contains(.primary))
                XCTAssertEqual(result.failedSlots, failed)
            }
        }
    }

    func testFocusedWindowCenterUsesFirstVisibleNormalWindowInCocoaCoordinates() throws {
        func window(pid: Int32 = 42, layer: Int = 0, alpha: Double = 1,
                    width: Double = 800, height: Double = 600) -> WindowBoundsEntry {
            WindowBoundsEntry(ownerPID: pid, layer: layer, alpha: alpha, x: 0, y: 0, width: width, height: height)
        }
        let ignored = [
            window(pid: 7), window(layer: 1), window(layer: -1), window(alpha: 0), window(alpha: -1),
            window(width: 1), window(height: 1), window(width: 0.5), window(height: 0.5),
        ]
        XCTAssertNil(ActiveWindowLocator.focusedWindowCenter(targetPID: 42, primaryHeight: 900, windows: ignored))
        let front = WindowBoundsEntry(ownerPID: 42, layer: 0, alpha: 0.5, x: -300, y: 70, width: 201, height: 101)
        let center = try XCTUnwrap(ActiveWindowLocator.focusedWindowCenter(
            targetPID: 42, primaryHeight: 900, windows: ignored + [front, window()]
        ))
        XCTAssertEqual(center.x, -199.5)
        XCTAssertEqual(center.y, 779.5)
    }

    // MARK: - Terms

    func testTermsParsingPreservesFirstAppearanceAndIgnoresBlankLinesAndComments() {
        let text = "  # Header\r\n\r\n  Swift # first\r\n\t语音\nSwift\r\n # ignored\n\t\nNew York\n语音"
        let document = TermsDocument(rawText: text)
        XCTAssertEqual(document.rawText, text)
        XCTAssertEqual(document.terms, ["Swift", "语音", "New York"])
        XCTAssertEqual(document.count, 3)
        XCTAssertTrue(document.contains(" Swift # arbitrary comment"))
        XCTAssertTrue(document.contains(" New York\r\n"))
        XCTAssertFalse(document.contains("first"))
        XCTAssertFalse(document.contains("New"))
        XCTAssertFalse(document.contains("# Header"))
        XCTAssertEqual(TermsDocument().terms, [])
        XCTAssertEqual(TermsDocument(rawText: " \n# header\r\n\t").count, 0)
    }

    func testTermsAddingSanitizesInputAndPreservesExistingTextAndBlankLines() {
        let cases: [(original: String, expected: String)] = [
            ("", "New York\n"),
            ("# Header\nSwift #keep", "# Header\nSwift #keep\nNew York\n"),
            ("# Header\nSwift\n", "# Header\nSwift\nNew York\n"),
            ("# Header\nSwift\n\n", "# Header\nSwift\n\nNew York\n"),
        ]
        for (original, expected) in cases {
            let document = TermsDocument(rawText: original)
            let result = document.adding(" \t New York  # comment to discard\r\n")
            XCTAssertEqual(result.added, "New York")
            XCTAssertEqual(result.document.rawText, expected)
            XCTAssertTrue(result.document.contains("New York"))
            XCTAssertEqual(document.rawText, original)
        }
    }

    func testTermsAddingRejectsEmptyAndDuplicateTermsWithoutChangingTheDocument() {
        let document = TermsDocument(rawText: "# Header\nSwift # existing\n\n")
        for input in ["", " \r\n\t ", "# comment", " Swift # duplicate"] {
            let result = document.adding(input)
            XCTAssertNil(result.added, "Input: \(input.debugDescription)")
            XCTAssertEqual(result.document, document)
        }
    }

    func testTermsAddingPreservesCRLFWithOrWithoutATrailingLineEnding() {
        for original in ["# Header\r\nKou", "# Header\r\nKou\r\n"] {
            let result = TermsDocument(rawText: original).adding("Swift")
            XCTAssertEqual(result.added, "Swift")
            XCTAssertEqual(result.document.rawText, "# Header\r\nKou\r\nSwift\r\n")
        }
    }

    func testTermsRemovingDeletesEveryExactMatchAndPreservesOtherLines() {
        let document = TermsDocument(rawText: "# Swift\n\n Swift # remove\n  SwiftUI  # keep\n\nSwift\nKou\n\n")
        let result = document.removing(" Swift # ignored")
        XCTAssertTrue(result.removed)
        XCTAssertEqual(result.document.rawText, "# Swift\n\n  SwiftUI  # keep\n\nKou\n\n")
        XCTAssertEqual(result.document.terms, ["SwiftUI", "Kou"])

        for input in ["", " # comment only", "Missing", "Swif"] {
            let absent = result.document.removing(input)
            XCTAssertFalse(absent.removed)
            XCTAssertEqual(absent.document, result.document)
        }
    }

    func testTermsRemovingHandlesAnUnterminatedLastLineAndTheLastRemainingTerm() {
        let document = TermsDocument(rawText: "# Keep\n\nKou\nSwift")
        let result = document.removing("Swift")
        XCTAssertTrue(result.removed)
        XCTAssertEqual(result.document.rawText, "# Keep\n\nKou\n")
        let retainedLastLine = TermsDocument(rawText: "Swift\r\nKou").removing("Swift")
        XCTAssertTrue(retainedLastLine.removed)
        XCTAssertEqual(retainedLastLine.document.rawText, "Kou\r\n")
        for original in ["Swift", "Swift\n", "Swift # comment\n Swift"] {
            let emptied = TermsDocument(rawText: original).removing("Swift")
            XCTAssertTrue(emptied.removed)
            XCTAssertEqual(emptied.document, TermsDocument())
        }
    }

    func testTermsRemovingMatchesCRLFLinesAndPreservesTheirLineEndings() {
        let document = TermsDocument(rawText: "# Keep\r\nSwift # remove\r\n\r\nKou\r\n Swift\r\n")
        let result = document.removing("Swift")
        XCTAssertTrue(result.removed)
        XCTAssertEqual(result.document.rawText, "# Keep\r\n\r\nKou\r\n")
    }

    func testTermsFilteringIsCaseInsensitiveTrimsTheQueryAndPreservesOrder() {
        let document = TermsDocument(rawText: "SwiftUI # Other\nswift\nSwiftUI\nKou\nKouSwift\n语音")
        XCTAssertEqual(document.filtered(by: "  sWiFt \t"), ["SwiftUI", "swift", "KouSwift"])
        XCTAssertEqual(document.filtered(by: "语"), ["语音"])
        XCTAssertEqual(document.filtered(by: "other"), [])
        for query in ["", " \t\r\n"] {
            XCTAssertEqual(document.filtered(by: query), ["SwiftUI", "swift", "Kou", "KouSwift", "语音"])
        }
    }

    // MARK: - History

    func testDictationRecordPreservesItsFields() {
        let id = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_000)
        var record = DictationRecord(id: id, text: "语音", timestamp: timestamp, durationSeconds: 2.5, pasted: false)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.text, "语音")
        XCTAssertEqual(record.timestamp, timestamp)
        XCTAssertEqual(record.durationSeconds, 2.5)
        XCTAssertFalse(record.pasted)
        record.pasted = true
        XCTAssertTrue(record.pasted)
    }

    func testHistoryInsertsNewestFirstAndEvictsTheOldestInsertion() {
        var history = DictationHistory(capacity: 3)
        let first = DictationRecord(text: "first", timestamp: Date(timeIntervalSince1970: 3), durationSeconds: 1, pasted: false)
        let second = DictationRecord(text: "second", timestamp: Date(timeIntervalSince1970: 2), durationSeconds: 2, pasted: true)
        let third = DictationRecord(text: "third", timestamp: Date(timeIntervalSince1970: 1), durationSeconds: 3, pasted: false)
        let fourth = DictationRecord(text: "fourth", timestamp: Date(timeIntervalSince1970: 0), durationSeconds: 4, pasted: false)
        XCTAssertEqual(history.capacity, 3)
        XCTAssertEqual(history.items, [])
        XCTAssertEqual(history.append(first), first)
        XCTAssertEqual(history.items, [first])
        history.append(second)
        history.append(third)
        XCTAssertEqual(history.items, [third, second, first])
        history.append(fourth)
        XCTAssertEqual(history.items, [fourth, third, second])
    }

    func testHistoryCapacityHasADefaultAndAtLeastOneSlot() {
        XCTAssertEqual(DictationHistory().capacity, 30)
        for capacity in [-1, 0, 1] {
            var history = DictationHistory(capacity: capacity)
            let first = DictationRecord(text: "first", durationSeconds: 0, pasted: false)
            let second = DictationRecord(text: "second", durationSeconds: 0, pasted: false)
            XCTAssertEqual(history.capacity, 1)
            history.append(first)
            XCTAssertEqual(history.items, [first])
            history.append(second)
            XCTAssertEqual(history.items, [second])
        }
    }

    func testHistoryEditsByIdentityAndCanBeReusedAfterClearing() {
        let first = DictationRecord(text: "same text", durationSeconds: 1, pasted: false)
        let second = DictationRecord(text: "same text", durationSeconds: 1, pasted: false)
        let unknown = UUID()
        var history = DictationHistory(capacity: 2)
        history.append(first)
        history.append(second)
        history.markPasted(id: unknown, pasted: true)
        history.remove(id: unknown)
        XCTAssertEqual(history.items, [second, first])

        history.markPasted(id: first.id, pasted: true)
        var pasted = first
        pasted.pasted = true
        XCTAssertEqual(history.items, [second, pasted])
        history.markPasted(id: first.id, pasted: false)
        XCTAssertEqual(history.items, [second, first])

        history.remove(id: second.id)
        history.remove(id: second.id)
        XCTAssertEqual(history.items, [first])
        history.clear()
        history.clear()
        XCTAssertEqual(history.items, [])
        XCTAssertEqual(history.capacity, 2)
        history.append(second)
        XCTAssertEqual(history.items, [second])
    }

    func testHistoryFilteringMatchesTextCaseInsensitivelyInHistoryOrder() {
        let first = DictationRecord(text: "A Swift note", durationSeconds: 1, pasted: false)
        let second = DictationRecord(text: "Kou", durationSeconds: 2, pasted: true)
        let third = DictationRecord(text: "SwiftUI note", durationSeconds: 3, pasted: false)
        var history = DictationHistory()
        for record in [first, second, third] {
            history.append(record)
        }
        XCTAssertEqual(history.filtered(by: "  sWiFt \n"), [third, first])
        XCTAssertEqual(history.filtered(by: "OU"), [second])
        XCTAssertEqual(history.filtered(by: "missing"), [])
        for query in ["", " \t\r\n"] {
            XCTAssertEqual(history.filtered(by: query), [third, second, first])
        }
        XCTAssertEqual(history.items, [third, second, first])
    }

    // MARK: - Streaming and setup

    func testAudioStreamHandlesSplitLinesAndEmitsCompleteEventsInOrder() {
        var parser = AudioStreamParser()
        XCTAssertEqual(parser.push(""), [])
        XCTAssertEqual(parser.push("AR"), [])
        XCTAssertEqual(parser.push("MED\r\nL 0."), [.armed])
        XCTAssertEqual(parser.push("25\nL 0.75\n\nARM"), [.level(0.25), .level(0.75)])
        XCTAssertEqual(parser.push("ED"), [])
        XCTAssertEqual(parser.push("\n"), [.armed])
        XCTAssertEqual(parser.push("\n"), [])
    }

    func testAudioStreamClampsFiniteLevelsAndIgnoresInvalidLines() {
        var parser = AudioStreamParser()
        let invalid = "unrelated\nARMED extra\nL\nL abc\nL NaN\nL infinity\nL -inf\nL 1e999\nL 0.5 extra\n"
        XCTAssertEqual(
            parser.push(invalid + "L -1\nL 0\nL 5e-1\nL 1\nL 2.5\n"),
            [.level(0), .level(0), .level(0.5), .level(1), .level(1)]
        )
    }

    func testAudioStreamDiscardsOverlongUnterminatedInputAndResynchronizes() {
        for (firstCount, secondCount) in [(5_000, 0), (3_000, 2_000)] {
            var parser = AudioStreamParser()
            // Without a bound, trimming the overlong line would emit an extra handshake.
            XCTAssertEqual(parser.push("ARMED" + String(repeating: " ", count: firstCount)), [])
            XCTAssertEqual(parser.push(String(repeating: " ", count: secondCount)), [])
            XCTAssertEqual(parser.push("\nARMED\nL 0."), [.armed])
            XCTAssertEqual(parser.push("25\n"), [.level(0.25)])
        }
    }

    func testAudioStreamDoesNotDiscardCompleteLinesFromLargeChunks() {
        var parser = AudioStreamParser()
        let events = parser.push("ARMED\n" + String(repeating: "L 0.25\nL 0.75\n", count: 400) + "L 0.")
        let levels: [AudioStreamParser.Event] = [.level(0.25), .level(0.75)]
        let expected = [.armed] + Array(repeating: levels, count: 400).flatMap { $0 }
        XCTAssertEqual(events, expected)
        XCTAssertEqual(parser.push("5\n"), [.level(0.5)])
    }

    func testSetupProgressParsesFiniteFractionsAndPreservesInternalDetailSpacing() {
        let cases: [(line: String, fraction: Double, detail: String)] = [
            (" \tPROGRESS 0.25   Loading  speech model \r\n", 0.25, "Loading  speech model"),
            ("PROGRESS 5e-1 正在准备", 0.5, "正在准备"),
            ("PROGRESS -0.5 Starting", 0, "Starting"),
            ("PROGRESS 0 Queued", 0, "Queued"),
            ("PROGRESS 1 Complete", 1, "Complete"),
            ("PROGRESS 2 Complete", 1, "Complete"),
        ]
        for (line, fraction, detail) in cases {
            let update = SetupProgressUpdate.parse(line: line)
            XCTAssertEqual(update?.fraction, fraction, "Line: \(line.debugDescription)")
            XCTAssertEqual(update?.detail, detail, "Line: \(line.debugDescription)")
        }
        XCTAssertEqual(SetupProgressUpdate(fraction: -1, detail: " x ").fraction, 0)
        let update = SetupProgressUpdate(fraction: 2, detail: " x ")
        XCTAssertEqual(update.fraction, 1)
        XCTAssertEqual(update.detail, " x ")
    }

    func testSetupProgressRejectsMalformedAndNonfiniteLines() {
        for line in [
            "", "0.5 Loading", "progress 0.5 Loading", "prefix PROGRESS 0.5 Loading",
            "PROGRESS", "PROGRESS \t", "PROGRESS Loading", "PROGRESS 0.5x Loading",
            "PROGRESS NaN Loading", "PROGRESS inf Loading", "PROGRESS -infinity Loading",
            "PROGRESS 1e999 Loading",
        ] {
            XCTAssertNil(SetupProgressUpdate.parse(line: line), "Line: \(line.debugDescription)")
        }
    }

    func testSetupProgressRejectsAbsentDetail() {
        for line in ["PROGRESS 0.5", "PROGRESS 0.5  \t\r\n"] {
            XCTAssertNil(SetupProgressUpdate.parse(line: line), "Line: \(line.debugDescription)")
        }
    }

    // MARK: - Metrics and elapsed time

    func testMetricsSummaryCountsTurnsAndFlagsAndComputesPercentiles() {
        let content = """
            12:00 ok=1 asr_ms=90 audio_ms=1400 chars=12
            12:01 ok=0 gated=1 asr_ms=20 audio_ms=1300 chars=0

            12:02 ok=1 asr_ms=110 audio_ms=1200 chars=3
            12:03 ok=1 asr_ms=40 audio_ms=1100 chars=7
            12:04 empty=1 asr_ms=70 audio_ms=1000
            12:05 ok=1 asr_ms=10 audio_ms=900 chars=5
            12:06 empty=1 asr_ms=80
            12:07 echo_dropped=1 asr_ms=30
            12:08 ok=1 echo_dropped=1 asr_ms=60
            12:09 gated=1 asr_ms=50
            12:10 asr_ms=500
            """
        let summary = MetricsSummary.parse(content)
        XCTAssertEqual(summary.totalTurns, 11)
        XCTAssertEqual(summary.okCount, 5)
        XCTAssertEqual(summary.gatedCount, 2)
        XCTAssertEqual(summary.emptyCount, 2)
        XCTAssertEqual(summary.echoDroppedCount, 2)
        XCTAssertEqual(summary.medianAsrMs, 60)
        XCTAssertEqual(summary.p90AsrMs, 110)
        XCTAssertEqual(summary.medianAudioMs, 1_200)
        XCTAssertEqual(summary.totalChars, 27)
    }

    func testMetricsSummaryIgnoresMalformedFieldsAndCountsNonblankLines() {
        let content = "  \r\nunknown ok=2 gated=NaN empty= echo_dropped=0 asr_ms=ten audio_ms=3.5 chars=1=2\r\n"
            + "ok=1 asr_ms=21 audio_ms=1200 chars=4 chars_extra=10\r\n  \t\r\n"
            + "asr_ms=999999999999999999999 chars=NaN gated empty=-1 chars"
        let summary = MetricsSummary.parse(content)
        XCTAssertEqual(summary.totalTurns, 3)
        XCTAssertEqual(summary.okCount, 1)
        XCTAssertEqual(summary.gatedCount, 0)
        XCTAssertEqual(summary.emptyCount, 0)
        XCTAssertEqual(summary.echoDroppedCount, 0)
        XCTAssertEqual(summary.medianAsrMs, 21)
        XCTAssertEqual(summary.p90AsrMs, 21)
        XCTAssertEqual(summary.medianAudioMs, 1_200)
        XCTAssertEqual(summary.totalChars, 4)
    }

    func testMetricsSummaryEmptyInputHasZeroCountsAndNoTimingSamples() {
        for content in ["", " \t\r\n\n"] {
            let summary = MetricsSummary.parse(content)
            XCTAssertEqual(summary.totalTurns, 0)
            XCTAssertEqual(summary.okCount, 0)
            XCTAssertEqual(summary.gatedCount, 0)
            XCTAssertEqual(summary.emptyCount, 0)
            XCTAssertEqual(summary.echoDroppedCount, 0)
            XCTAssertNil(summary.medianAsrMs)
            XCTAssertNil(summary.p90AsrMs)
            XCTAssertNil(summary.medianAudioMs)
            XCTAssertEqual(summary.totalChars, 0)
        }
    }

    func testElapsedFormattingAcrossZeroAndMinuteBoundaries() {
        let cases: [(seconds: Double, display: String)] = [
            (-100, "0.0s"), (-0.01, "0.0s"), (0, "0.0s"),
            (3.24, "3.2s"), (3.26, "3.3s"),
            (59.94, "59.9s"), ((60.0).nextDown, "60.0s"), (60, "1:00"),
            (65.9, "1:05"), (119.9, "1:59"), (120, "2:00"), (3_600, "60:00"),
        ]
        for (seconds, display) in cases {
            XCTAssertEqual(ElapsedFormatter.format(seconds), display, "Input: \(seconds)")
        }
    }

    func testElapsedWarningStartsAtExactly105Seconds() {
        XCTAssertEqual(ElapsedFormatter.warningSeconds, 105)
        XCTAssertFalse(ElapsedFormatter.isNearLimit(-1))
        XCTAssertFalse(ElapsedFormatter.isNearLimit((105.0).nextDown))
        XCTAssertTrue(ElapsedFormatter.isNearLimit(105))
        XCTAssertTrue(ElapsedFormatter.isNearLimit((105.0).nextUp))
        XCTAssertTrue(ElapsedFormatter.isNearLimit(120))
    }

    private func assertEvent(
        _ expected: ShortcutDecision,
        _ engine: inout ShortcutEngine,
        _ kind: KeyEventKind,
        key: UInt16 = 0,
        modifiers: ModifierFlags = [],
        at time: Double,
        enabled: Bool = true,
        recording: Bool = false,
        canCancel: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let actual = engine.receive(
            kind: kind, keyCode: key, modifiers: modifiers, time: time,
            enabled: enabled, isRecording: recording, canCancel: canCancel
        )
        XCTAssertEqual(
            actual, expected,
            "\(engine.primary), secondary Option+Space \(engine.secondaryOptionSpace), \(engine.mode): \(kind), key \(key), modifier mask \(modifiers.rawValue), time \(time)",
            file: file, line: line
        )
    }
}
