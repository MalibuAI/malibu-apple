/// The published values an enclave must match (malibu-core
/// `sdk/reference/malibu-tee-reference.json`).
struct EnclaveReference {
    struct Image {
        let mrtd: String
        /// RTMR0 to RTMR2. RTMR3 changes with every release and is checked
        /// through the event log instead.
        let rtmr: [String]
    }

    /// Any one of these is accepted, so a new image can ship in the app before
    /// the service moves to it.
    var images: [Image]
    var appID: String
    var keyProviderID: String

    static let malibuProduction = EnclaveReference(
        images: [
            // dstack OS image of the production gateway CVM (tdx.small: 1 vCPU / 2 GB)
            Image(
                mrtd: "2a674327c50218dba880066b349b8d559d749ed68dce33fd651c184a877d084b07a9e583767a7ad5da13ed91deec2b70",
                rtmr: [
                    "68102e7b524af310f7b7d426ce75481e36c40f5d513a9009c046e9d37e31551f0134d954b496a3357fd61d03f07ffe96",
                    "21d36d7a206505748362d8d6621add7d1ffd286f9f0621a9186f78f4cf83d7534453349f8ba88e4855e43c083628c33a",
                    "d234c5ee806a40c0290470f72eba805ef56d002a03b671b663370d9567a4fde7e0e9b16860a12bf4c5bbafa75f5a85a6",
                ]
            ),
            // dstack OS image of the production gateway CVM (tdx.medium: 2 vCPU / 4 GB)
            Image(
                mrtd: "2a674327c50218dba880066b349b8d559d749ed68dce33fd651c184a877d084b07a9e583767a7ad5da13ed91deec2b70",
                rtmr: [
                    "027b610ab0555482f8a3868524093bdf3cdbe2539f81dfeeb886864654cb2fe3422f7fc36d4bab6fa46683aad11d1ba7",
                    "21d36d7a206505748362d8d6621add7d1ffd286f9f0621a9186f78f4cf83d7534453349f8ba88e4855e43c083628c33a",
                    "d234c5ee806a40c0290470f72eba805ef56d002a03b671b663370d9567a4fde7e0e9b16860a12bf4c5bbafa75f5a85a6",
                ]
            ),
        ],
        appID: "703a48245c795bc4648772e2252fa3de31167a06",
        keyProviderID: "3059301306072a8648ce3d020106082a8648ce3d03010703420004e8e325a477b0bf22800dc927a46c68638938d283fe73d1f9028eeac7028193f3470122193875f598b7addc503e534712ab437b4120776bbac32ddf8897f844ee"
    )
}
