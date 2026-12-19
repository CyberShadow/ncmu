{ pkgs }:
pkgs.python3Packages.buildPythonPackage {
  pname = "drgn";
  version = "0.3.0+unknown";
  pyproject = true;
  src = pkgs.fetchzip {
    url = "https://codeload.github.com/brenns10/drgn/tar.gz/eeb4bc61d7d63d80651cbe611c5aab2aac1f707e";
    extension = "tar.gz";
    hash = "sha256-9iyCJ+7hg9dH3rd7MRY6Z0hpmRyja/eWmITmpwVm5BA=";
  };
  patches = [ ./read-only-btf.patch ];
  build-system = with pkgs.python3Packages; [ setuptools ];
  nativeBuildInputs = with pkgs; [ autoconf automake libtool pkg-config ];
  buildInputs = with pkgs; [ elfutils libbpf pcre2 ];
  env.CONFIGURE_FLAGS = "--disable-openmp --without-libdebuginfod --with-libbpf";
  doCheck = false;
  pythonImportsCheck = [ "drgn" ];
}
