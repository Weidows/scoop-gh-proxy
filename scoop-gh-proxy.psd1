@{
    Author           = 'Weidows'
    Description      = 'Tab completion for the `scoop gh` subcommand (scoop-gh-proxy), layered on scoop-completion.'
    RootModule       = 'scoop-gh-proxy.psm1'
    ModuleVersion    = '1.1.0'
    GUID             = 'b1f4f0b2-3c9a-4a1e-9f6d-2d7c8e5a1c33'
    PowerShellVersion = '5.0'

    FunctionsToExport    = @()
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()

    PrivateData = @{
        PSData = @{
            Tags       = @('scoop', 'tab', 'completion', 'gh-proxy')
            ProjectUri = 'https://github.com/Weidows/scoop-gh-proxy'
            LicenseUri = 'https://github.com/Weidows/scoop-gh-proxy/blob/main/LICENSE'
        }
    }
}
