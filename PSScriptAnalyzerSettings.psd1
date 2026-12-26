@{
    ExcludeRules = @(
        # Projet WPF/PowerShell historique : beaucoup de fonctions internes ont des noms GUI
        # (Refresh-*, Build-*) ou des pluriels. Les renommer casserait les appels existants.
        'PSUseApprovedVerbs',
        'PSUseSingularNouns',

        # Fonctions internes non cmdlets publiques : ajouter SupportsShouldProcess partout
        # alourdirait le code sans benefice pour les appels GUI actuels.
        'PSUseShouldProcessForStateChangingFunctions',

        # Les adaptateurs de jeu partagent des signatures communes; certains jeux n'utilisent pas
        # tous les parametres (cfg, message, waitSeconds...), volontairement.
        'PSReviewUnusedParameter',

        # Faux positifs sur Start-Job quand les valeurs sont passees via param()/ArgumentList.
        'PSUseUsingScopeModifierInNewRunspaces',

        # Certains appels RCON/Steam utilisent le vocabulaire Password attendu par les protocoles.
        'PSAvoidUsingPlainTextForPassword',

        # Plusieurs operations best-effort ignorent volontairement les erreurs (tray, stop force,
        # sondes fichiers/processus). Les tests couvrent les chemins critiques.
        'PSAvoidUsingEmptyCatchBlock'
    )
}
