//
//  Item.swift
//  TaoS
//
//  Created by Grigoriy Bakunov on 04.06.2026.
//

import Foundation

struct TaoDeviceRecord: Identifiable, Hashable {
    let accountID: String
    let deviceID: String
    let label: String

    var id: String {
        "\(accountID):\(deviceID)"
    }
}
