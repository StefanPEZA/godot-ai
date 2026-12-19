# Pull updates from upstream (hi-godot/godot-ai main) into this fork's master,
# then push master to origin. Stops on conflicts and leaves them for you.
$ErrorActionPreference = 'Stop'

function Invoke-Git {
    & git @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed (exit $LASTEXITCODE)" }
}

Set-Location (& git rev-parse --show-toplevel)

foreach ($remote in 'origin', 'upstream') {
    & git remote get-url $remote *> $null
    if ($LASTEXITCODE -ne 0) { throw "Missing git remote '$remote'. See INSTALL.md." }
}

if (& git status --porcelain --untracked-files=no) {
    throw 'Uncommitted changes. Commit or stash them first.'
}

Invoke-Git fetch upstream --prune
Invoke-Git checkout master
Invoke-Git pull --ff-only origin master

& git merge-base --is-ancestor upstream/main master
if ($LASTEXITCODE -eq 0) {
    Write-Host 'Already up to date with upstream/main.'
} else {
    & git merge upstream/main -m 'Merge upstream/main into master'
    if ($LASTEXITCODE -ne 0) {
        Write-Host ''
        Write-Host "Merge conflict. Resolve the files, 'git add' them, run 'git commit',"
        Write-Host "then 'git push origin master'. Or undo with 'git merge --abort'."
        exit 1
    }
}

Invoke-Git push origin master
Write-Host 'master is synced with upstream/main and pushed to origin.'
