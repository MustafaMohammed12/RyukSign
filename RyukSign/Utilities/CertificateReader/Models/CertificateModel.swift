//
//  Certificate.swift
//  feather
//
//  Created by samara on 5/18/24.
//  Copyright (c) 2024 Samara M (khcrysalis)
//

import Foundation

// MARK: - Certificate (Mobileprovision file)
struct Certificate: Codable {
	var AppIDName: String
	var ApplicationIdentifierPrefix: [String]?
	var CreationDate: Date
	var Platform: [String]
	var IsXcodeManaged: Bool?
	var DeveloperCertificates: [Data]?
	var derEncodedProfile: Data
	var PPQCheck: Bool?
	var Entitlements: [String: AnyCodable]?
	var ExpirationDate: Date
	var Name: String
	var ProvisionsAllDevices: Bool?
	var ProvisionedDevices: [String]?
	var TeamIdentifier: [String]
	var TeamName: String
	var TimeToLive: Int
	var UUID: String
	var Version: Int

	// Non-essential fields decode leniently: a profile missing
	// e.g. Platform or DER-Encoded-Profile must not gate the
	// prefix / application-identifier the signer needs. Types
	// stay non-optional so existing call sites keep compiling;
	// absent values fall back to empty / distant-past defaults.
	init(from decoder: Decoder) throws {
		let container = try decoder.container(keyedBy: CodingKeys.self)
		AppIDName = try container.decodeIfPresent(String.self, forKey: .AppIDName) ?? ""
		ApplicationIdentifierPrefix = try container.decodeIfPresent([String].self, forKey: .ApplicationIdentifierPrefix)
		CreationDate = try container.decodeIfPresent(Date.self, forKey: .CreationDate) ?? .distantPast
		Platform = try container.decodeIfPresent([String].self, forKey: .Platform) ?? []
		IsXcodeManaged = try container.decodeIfPresent(Bool.self, forKey: .IsXcodeManaged)
		DeveloperCertificates = try container.decodeIfPresent([Data].self, forKey: .DeveloperCertificates)
		derEncodedProfile = try container.decodeIfPresent(Data.self, forKey: .derEncodedProfile) ?? Data()
		PPQCheck = try container.decodeIfPresent(Bool.self, forKey: .PPQCheck)
		Entitlements = try container.decodeIfPresent([String: AnyCodable].self, forKey: .Entitlements)
		ExpirationDate = try container.decodeIfPresent(Date.self, forKey: .ExpirationDate) ?? .distantPast
		Name = try container.decodeIfPresent(String.self, forKey: .Name) ?? ""
		ProvisionsAllDevices = try container.decodeIfPresent(Bool.self, forKey: .ProvisionsAllDevices)
		ProvisionedDevices = try container.decodeIfPresent([String].self, forKey: .ProvisionedDevices)
		TeamIdentifier = try container.decodeIfPresent([String].self, forKey: .TeamIdentifier) ?? []
		TeamName = try container.decodeIfPresent(String.self, forKey: .TeamName) ?? ""
		TimeToLive = try container.decodeIfPresent(Int.self, forKey: .TimeToLive) ?? 0
		UUID = try container.decodeIfPresent(String.self, forKey: .UUID) ?? ""
		Version = try container.decodeIfPresent(Int.self, forKey: .Version) ?? 0
	}

	enum CodingKeys: String, CodingKey {
		case AppIDName,
			 ApplicationIdentifierPrefix,
			 CreationDate,
			 Platform,
			 IsXcodeManaged,
			 DeveloperCertificates,
			 PPQCheck,
			 Entitlements,
			 ExpirationDate,
			 Name,
			 ProvisionsAllDevices,
			 ProvisionedDevices,
			 TeamIdentifier,
			 TeamName,
			 TimeToLive,
			 UUID,
			 Version
		case derEncodedProfile = "DER-Encoded-Profile"
	}
}
