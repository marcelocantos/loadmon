# Mutation audit, 20 November 2026

The baseline was local `master` at `55c9fe1`. Each source edit was applied alone and reverted after a file-specific Swift test run. The table counts only these selected mutations. The clean baseline passed all 120 tests on a warm rerun after a real-kernel calibration fell below its fixture threshold in the first run.

## Results by source file

| File | Tried | Caught by baseline | Equivalent | Real gaps | Other | Gaps closed |
|---|---:|---:|---:|---:|---:|---:|
| Config.swift | 1 | 0 | 0 | 1 | 0 | 1 |
| Daemon.swift | 12 | 5 | 0 | 7 | 0 | 7 |
| DaemonAPI.swift | 5 | 1 | 0 | 4 | 0 | 4 |
| Database.swift | 9 | 3 | 0 | 6 | 0 | 6 |
| Detector.swift | 3 | 1 | 0 | 2 | 0 | 2 |
| IncidentAPI.swift | 1 | 0 | 0 | 1 | 0 | 1 |
| KernelProbe.swift | 4 | 1 | 0 | 3 | 0 | 3 |
| Ledger.swift | 7 | 2 | 0 | 5 | 0 | 5 |
| OverviewAPI.swift | 2 | 0 | 0 | 2 | 0 | 2 |
| Projects.swift | 1 | 0 | 1 | 0 | 0 | 0 |
| Rules.swift | 4 | 0 | 0 | 4 | 0 | 4 |
| SQLite.swift | 1 | 1 | 0 | 0 | 0 | 0 |
| Schema.swift | 3 | 3 | 0 | 0 | 0 | 0 |
| VolumeWalk.swift | 2 | 1 | 0 | 1 | 0 | 1 |
| WorkloadAPI.swift | 2 | 0 | 0 | 2 | 0 | 2 |
| main.swift | 1 | 1 | 0 | 0 | 0 | 0 |
| Total | 58 | 19 | 1 | 38 | 0 | 38 |

## Individual mutations

| ID | Source and function | Edit | Baseline result | Evidence |
|---|---|---|---|---|
| D01 | `Daemon.swift` · `tick` | Restore the 60-second maximum sampling interval | caught | `samplerRecordsAnOverrunAtItsActualRate` |
| D02 | `Daemon.swift` · `tick` | Save the first system baseline even when the process listing failed | gap | `samplerWaitsForAFirstSuccessfulListing` rejected the mutant (`e26c530`). |
| D03 | `Daemon.swift` · `tick` | Advance the existing baseline on a failed process listing | caught | `samplerPreservesLiveProcessesThroughAListingFailure` |
| D04 | `Daemon.swift` · `tick` | Persist system samples even when the volume was unmeasured | caught | `samplerClassifiesAFullVolumeAndOmitsFailedReadings` |
| D05 | `Daemon.swift` · `systemTotals` | Extend the requested window by one nominal tick when clipping an overrun | gap | `systemTotalsClipALongTickToTheRequestedWindow` rejected the mutant (`3679f6d`). |
| D06 | `Daemon.swift` · `processGraph` | Fill an overrun with synthetic idle points up to its end | gap | `processGraphUsesMeasuredOverrunIntervals` rejected the mutant (`33a3ba9`). |
| D07 | `Daemon.swift` · `processGraph` | Use the nominal interval to divide CPU and GPU deltas | gap | `processGraphUsesMeasuredGpuDuration` rejected the mutant (`34f98c3`). |
| D08 | `Daemon.swift` · `foldIfDue` | Cap detector duration at the nominal fold instead of extending it | gap | `anOverrunCountsAsTheFullDurationForCPURules` rejected the mutant (`31834bc`). |
| D09 | `Daemon.swift` · `writeFolds` | Discard pending folds on a database error | caught | `samplerRetriesRolledBackFolds` |
| D10 | `Daemon.swift` · `stop` | Close the database without flushing buffered and pending folds | caught | `samplerClassifiesAFullVolumeAndOmitsFailedReadings`, `samplerRetriesRolledBackFolds` |
| A01 | `DaemonAPI.swift` · `queryTimestamp` | Round negative fractions down | gap | `queryWindowsTruncateNegativeFractions` rejected the mutant (`43138f4`). |
| A02 | `DaemonAPI.swift` · `queryTimestamp` | Round positive fractions up | caught | `journeyRejectsOutOfRangeTimestampsAndKeepsServing` |
| A03 | `DaemonAPI.swift` · `processRoute` | Compute live sample rates using the nominal tick | gap | `processSampleAPIUsesTheActualTickDuration` rejected the mutant (`e3b3a2d`). |
| DB01 | `Database.swift` · `writeMinutes` | Retain cached text IDs after the transaction rolls back | caught | `retryingRolledBackFoldsDoesNotReuseUncommittedTextIDs` |
| DB02 | `Database.swift` · `pruneEndedProcs` | Drop the live-child reference check | gap | `retentionKeepsAnEndedParentOfALiveProcess` rejected the mutant (`acf83c0`). |
| DB03 | `Database.swift` · `pruneEndedProcs` | Drop the process-hour reference check | gap | `retentionKeepsExactCutoffAndReferencedProcessRows` rejected the mutant (`08387aa`). |
| S01 | `Schema.swift` · `stepEight` | Omit the process-minute prune index | caught | `pruningEndedProcessesScansOnlyTheProcTableOnce` |
| S02 | `Schema.swift` · `stepEight` | Omit the process-hour prune index | caught | `pruningEndedProcessesScansOnlyTheProcTableOnce` |
| S03 | `Schema.swift` · `stepEight` | Omit the parent index used for prune and foreign-key actions | caught | `pruningEndedProcessesScansOnlyTheProcTableOnce` |
| DE01 | `Detector.swift` · `record` | Treat every disk reading as measured | gap | `failedVolumeProbesDoNotCreateAFullDiskAlarm` rejected the mutant (`dcc400b`). |
| L01 | `Ledger.swift` · `tick` | Treat a failed listing as a successful empty listing | caught | `samplerPreservesLiveProcessesThroughAListingFailure` |
| L02 | `Ledger.swift` · `tick` | Assign the default duration to each workload point | caught | `samplerRecordsAnOverrunAtItsActualRate` |
| L03 | `Ledger.swift` · `workloadTotals` | Report the latest CPU rate as the peak | gap | `workloadPeakKeepsAnEarlierFasterTick` rejected the mutant (`88eaba3`). |
| R01 | `Rules.swift` · `systemState` | Remove the explicit critical state at zero free bytes | gap | `zeroFreeSpaceIsCriticalEvenWithTheCriticalFloorDisabled` rejected the mutant (`8d16096`). |
| R02 | `Rules.swift` · `fillRate` | Include unmeasured points in the fitted line | gap | `unmeasuredDiskPointsDoNotChangeTheBurstProjection` rejected the mutant (`6a686a2`). |
| R03 | `Rules.swift` · `freeFall` | Include unmeasured points in the burst's drop | gap | `unmeasuredDiskPointsDoNotChangeTheBurstProjection` rejected the mutant (`6a686a2`). |
| R04 | `Rules.swift` · `systemState` | Require a burst to exceed its configured minimum fall | gap | `theExactMinimumFallQualifiesAsABurst` rejected the mutant (`82e2019`). |
| P01 | `Projects.swift` · `project(_:within:)` | Use the result of atomic set insertion to detect a pending lookup | equivalent | Both forms check membership and insert the same key under the same lock. Only the return value of the insertion is used. |
| W01 | `WorkloadAPI.swift` · `workloadSeries` | Compute live workload CPU rate using the nominal tick | gap | `workloadSeriesUsesActualDurationAndOpenStart` rejected the mutant (`8eb5192`). |
| DB04 | `Database.swift` · `sysSamples` | Swap inclusive and exclusive timestamp boundaries | gap | `systemSamplePaginationRespectsBothBoundsAndReportsMore` rejected the mutant (`308403c`). |
| DB05 | `Database.swift` · `sysSamples` | Fetch only `limit` rows so truncation is missed | gap | `systemSamplePaginationRespectsBothBoundsAndReportsMore` rejected the mutant (`308403c`). |
| DB06 | `Database.swift` · `hourly` | Delete the process minute exactly on the retention cutoff | gap | `retentionKeepsExactCutoffAndReferencedProcessRows` rejected the mutant (`08387aa`). |
| DB07 | `Database.swift` · `writeMinuteRows` | Swap own and reaped CPU bindings when writing process minutes | caught | `aMinuteIsWrittenInOneTransactionAndRolledUp` |
| DB08 | `Database.swift` · `hourly` | Take maximum process CPU milliseconds instead of summing minutes | gap | `processHourSumsSeparateMinutesAndKeepsTheirPeak` rejected the mutant (`23bbe35`). |
| DB09 | `Database.swift` · `hourly` | Start initial catch-up at the current hour and ignore stored history | caught | `aMinuteIsWrittenInOneTransactionAndRolledUp` |
| L04 | `Ledger.swift` · `rise` | Charge a reset counter's new value as a measured delta | gap | `aCumulativeCounterResetDoesNotInventActivity` rejected the mutant (`6f9a2f6`). |
| L05 | `Ledger.swift` · `appendRing` | Keep only moving samples with unchanged memory | gap | `aMemoryStepAtTheRingThresholdIsRecorded` rejected the mutant (`59ba5b3`). |
| L06 | `Ledger.swift` · `appendRing` | Drop a memory step exactly on the threshold | gap | `aMemoryStepAtTheRingThresholdIsRecorded` rejected the mutant (`59ba5b3`). |
| L07 | `Ledger.swift` · `tick` | Omit reaped CPU from workload accumulation | gap | `workloadRingIncludesReapedCPUThatWasNeverSeen` rejected the mutant (`384de29`). |
| A04 | `DaemonAPI.swift` · `window` | Accept query bounds that round to the same second | gap | `queryWindowsRejectZeroWidthAfterTruncation` rejected the mutant (`d453aa6`). |
| A05 | `DaemonAPI.swift` · `staleReason` | Ignore a recent fold error in freshness | gap | `aRecentFailedWriteMakesHealthStale` rejected the mutant (`d2ef76d`). |
| O01 | `OverviewAPI.swift` · `overview` | Reject the documented 60-second minimum window | gap | `overviewAcceptsItsMinimumWindow` rejected the mutant (`a7a0384`). |
| O02 | `OverviewAPI.swift` · `overviewDisk` | Report the hourly estimate for the burst time-to-full | gap | `pressureAndOverviewReportDistinctDiskProjections` rejected the mutant (`423654b`). |
| W02 | `WorkloadAPI.swift` · `workloadSeries` | Include the requested start and exclude the requested end | gap | `workloadSeriesUsesActualDurationAndOpenStart` rejected the mutant (`8eb5192`). |
| K01 | `KernelProbe.swift` · `list` | Return at most one process from a successful kernel listing | caught | `calibrationAZombieStaysListedAndReadable` |
| VW01 | `VolumeWalk.swift` · `OccupancyWalker.request` | Discard census requests | caught | `journeyAWorseDiskLevelStartsACensus` |
| C01 | `Config.swift` · `parse` | Ignore the configured minimum disk burst size | gap | `diskBurstConfigPreservesTheConfiguredThreshold` rejected the mutant (`aeffc89`). |
| I01 | `IncidentAPI.swift` · `pressureJSON` | Report zero for the burst's measured free-space fall | gap | `pressureAndOverviewReportDistinctDiskProjections` rejected the mutant (`423654b`). |
| DE02 | `Detector.swift` · `fold` | Drop the callback that requests a census after disk pressure worsens | caught | `journeyAWorseDiskLevelStartsACensus` |
| V03 | `VolumeWalk.swift` · `VolumeWalk.list` | Keep one more blocked path than the stated cap | gap | `theCensusCapsTheBlockedSampleButCountsEveryEntry` rejected the mutant (`fbfbc0d`). |
| SQL01 | `SQLite.swift` · `transaction` | Leave a failed SQLite transaction open | caught | `retryingRolledBackFoldsDoesNotReuseUncommittedTextIDs` |
| K02 | `KernelProbe.swift` · `list` | Return an empty list when the kernel size probe fails | gap | `processListingErrorsAreDistinctFromAnEmptySnapshot` rejected the mutant (`1fd6a4a`). |
| K03 | `KernelProbe.swift` · `list` | Return an empty list on a non-ENOMEM kernel error | gap | `processListingErrorsAreDistinctFromAnEmptySnapshot` rejected the mutant (`1fd6a4a`). |
| K04 | `KernelProbe.swift` · `list` | Return an empty list after exhausting the kernel retries | gap | `processListingErrorsAreDistinctFromAnEmptySnapshot` rejected the mutant (`1fd6a4a`). |
| D11 | `Daemon.swift` · `writeFolds` | Discard the pending hourly rollup when its transaction fails | gap | `hourlyFailureKeepsTheMinuteCommitAndRetriesOnlyTheHour` rejected the mutant (`73213c1`). |
| D12 | `Daemon.swift` · `writeFolds` | Suppress successful minute-write status after a later hourly failure | gap | `hourlyFailureKeepsTheMinuteCommitAndRetriesOnlyTheHour` rejected the mutant (`73213c1`). |
| DE03 | `Detector.swift` · `fold` | Resolve project paths synchronously without a deadline | gap | `aDetectorFoldDoesNotWaitForTheProjectVolume` rejected the mutant (`f67ac70`). |
| M01 | `main.swift` · `daemon startup` | Disconnect the detector from its census request callback | caught | `journeyAWorseDiskLevelStartsACensus` |

## Open digest findings

| Digest | Regression test | Commit |
|---:|---|---|
| 6 | `restartingWithinAMinuteMergesBothLivesIntoTheHour` | `eccea31` |
| 7 | `aLongShutdownPreservesUnfoldedProcessHoursWithinRetention` | `e9aacfb` |
| 9 | `aZombieReapedAfterListingDoesNotDoubleCountItsCPU` | `21ef260` |
| 10 | `aFailedCPUProbePreservesTheCounterBaseline` | `603d0bb` |
| 11 | `aNetworkInterfaceSwitchStartsANewTrafficBaseline` | `b84de02` |
| 12 | `censusChargesHardLinkedBlocksOnce` | `4a6f386` |
| 13 | `aProjectWithAnUnreadableSubdirectoryHasUnknownSize` | `635387b` |
| 14 | `onlyOneSamplerCanOwnADataDirectory` | `33b36ea` |
| 15 | `endedAgentsReleaseIDsWhileOrdinaryWorkloadsKeepThem` | `5f4338d` |
| 16 | `backToBackRunsKeepTheirOwnMeasurements` | `a1a097c` |
| 17 | `samplesInTheSameSecondKeepBothTrafficDeltas` | `a677bcc` |

## Cross-model review, 21 November 2026

Integrator 24 (Claude Opus) reviewed the branch `filler/test-audit-2026-11-20` (`a677bcc`), which a Codex agent wrote, before the squash onto `master`.

- Five of the reported gaps were re-applied in a scratch worktree: L05, C01, V03, R04 and A04. The new test failed on each.
- The one equivalence claim, P01, holds. For a `Set`, `contains` followed by `insert` and `!insert(_:).inserted` give the same answer and leave the same set.
- Each of the 11 digest fixes was undone on its own, and its named regression test then failed. Ten were reversed with `git apply -R`. `603d0bb` overlaps `b84de02`, so it was undone by hand, by charging CPU against the prior reading's counters again.
- On the branch tip, `swift test --jobs 2` passed 160 tests, and `LOADMON_JOURNEY=1 swift test --jobs 2 --filter LoadmonJourneyTests` passed 8 journeys (pueue 1137). The maker's journey failure, `journeyAProjectsUsualBurstStaysQuietUnlessTheDiskIsLow` at load 160, did not recur. 🎯T21 records the same failure on `master`'s code at load 100.
- Residue: after `635387b`, an unreadable directory anywhere under a project or one of its outside locations makes the project's size unknown, so its runs are filed without a size. Files that vanish during the walk do not cause this: a walk run against a directory where files were constantly created and deleted returned a size 200 times out of 200, with one churning thread and with four. The cost of the extra `lstat` per file in the full-volume census was not measured.
