const manifestPath = ".release-please-manifest.json";
const releasePaths = ["mix.exs", manifestPath, "CHANGELOG.md"];
const projectVersion = /^  def project do\n    \[\n      app: :zaq,\n      version: "(\d+\.\d+\.\d+)",$/m;

function isReleasePathSet(paths) {
  return paths.includes("mix.exs") && paths.includes(manifestPath) &&
    paths.every(path => releasePaths.includes(path));
}

function releaseFiles(commit, git) {
  const tree = git("ls-tree", "-z", commit, "--", ...releasePaths).toString().split("\0").filter(Boolean);
  if (tree.length !== releasePaths.length || tree.some(entry => !entry.startsWith("100644 blob "))) {
    throw new Error("Release metadata must be regular tracked files");
  }
  const decode = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true });
  const project = decode.decode(git("cat-file", "blob", `${commit}:mix.exs`));
  const manifest = JSON.parse(decode.decode(git("cat-file", "blob", `${commit}:${manifestPath}`)));
  const version = project.match(projectVersion)?.[1];
  if (!version || Object.keys(manifest).length !== 1 || manifest["."] !== version) {
    throw new Error("Release manifest and Mix project must declare the same version");
  }
  return { version, versionlessProject: project.replace(projectVersion, line => line.replace(`"${version}"`, '""')) };
}

function isReleaseMetadataChange(comparisons, git) {
  try {
    return comparisons.every(({ from, to, paths }) => {
      if (paths.length === 0) return true;
      if (!isReleasePathSet(paths)) return false;
      const before = releaseFiles(from, git);
      const after = releaseFiles(to, git);
      return before.version !== after.version && before.versionlessProject === after.versionlessProject;
    });
  } catch {
    return false;
  }
}

module.exports = { isReleasePathSet, isReleaseMetadataChange };
