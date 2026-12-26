' Lance GDS Jeux sans jamais afficher de console cmd/PowerShell, meme brievement -
' contrairement a "Launch GdS Jeux.bat" (cmd.exe cree par Windows au double-clic sur un .bat,
' visible le temps que PowerShell demarre et affiche l'ecran de demarrage - signale par
' l'utilisateur 2026-08-30 : "on voit une seconde de la fenetre vide"). WScript.Shell.Run avec
' le style de fenetre 0 (cache) est le mecanisme standard/fiable pour ca ; wscript.exe lui-meme
' (executable par defaut pour les .vbs) n'a aucune fenetre.
'
' Garde "Launch GdS Jeux.bat" intact a cote de celui-ci : utile pour voir les messages d'erreur
' dans une vraie console si quelque chose plante au demarrage (ce lanceur-ci, silencieux, ne
' montre jamais rien meme en cas d'erreur).

Set objShell = CreateObject("WScript.Shell")
scriptDir = CreateObject("Scripting.FileSystemObject").GetParentFolderName(WScript.ScriptFullName)
command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -sta -WindowStyle Hidden -File """ & scriptDir & "\GdSJeux.ps1"""
objShell.Run command, 0, False
