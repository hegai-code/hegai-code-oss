import Foundation
import CCRemoteKit

/// «Удалить с машины» в одном месте: лист «Проекты» и шторка спрашивают одно и то же
/// (права, живые сессии), поэтому правило не дублируется во view.
@MainActor
enum ProjectRemoval {
    /// Почему удалить нельзя (nil — можно). `origin == nil` — вызывающий не знает, откуда
    /// проект (шторка не держит опись агента): тогда решает сам агент и отказывает
    /// словами `ProjectAdmin.describeRemoveError`.
    static func blockReason(client: CentralClient, machineId: String, cwd: String, label: String,
                            live: Int, origin: ProjectOrigin?, originKnown: Bool = true) -> String? {
        let machine = client.machines.first { $0.machine.machineId == machineId }
        let busy = live > 0
            || ProjectAdmin.cwdIsBusy(machine: machine, cwd: cwd, label: label, runs: client.activeRuns)
        return ProjectAdmin.removeBlockReason(machine: machine, origin: originKnown ? origin : .root, busy: busy)
    }
}
