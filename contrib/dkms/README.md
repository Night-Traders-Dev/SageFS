# DKMS installation

`src/kernel/dkms.conf` lets DKMS rebuild SageFS whenever the matching kernel
headers are installed. DKMS rebuilds against the exact kernel version; it does
not make one module work across kernels.

```bash
version=0.6.1
sudo install -d /usr/src/sagefs-$version
sudo install -m 0644 src/kernel/Makefile src/kernel/dkms.conf \
	src/kernel/sagefs.c /usr/src/sagefs-$version/
sudo dkms add -m sagefs -v $version
sudo dkms build -m sagefs -v $version
sudo dkms install -m sagefs -v $version
sudo depmod -a
```

Verify the installed module:

```bash
dkms status -m sagefs
modinfo sagefs
```

Remove it with `sudo dkms remove -m sagefs -v $version --all`.

The `sagefs.ko` produced by DKMS typically lands under
`/lib/modules/<kver>/updates/dkms/`; use `modinfo -n sagefs` to see the exact
path on your system. It can be used with the systemd unit in
[`../systemd/`](../systemd/README.md).
The source must be installed under `/usr/src/<package>-<version>` for DKMS;
the commands above copy only the three build inputs, not the generated build
artifacts.

DKMS cannot be exercised without root. Test the configuration in a disposable
VM or host where installing kernel modules is acceptable. If the build fails,
check that the running kernel's headers are installed at
`/lib/modules/$(uname -r)/build`.

On Secure Boot systems the module must be signed. DKMS uses the configured
signing key/MOK; if no key is enrolled, loading the module can fail even when
the build succeeds. Enroll the DKMS MOK or disable Secure Boot in the test VM.

## Debian packages

The repository also carries Debian packaging at the top level:

```bash
dpkg-buildpackage -b -us -uc
sudo apt install ../sagefs-dkms_*.deb ../sagefs-tmp_*.deb
```

`sagefs-dkms` installs the DKMS source and registers it with DKMS; `sagefs-tmp`
installs the unit but does not enable it. See
[`../systemd/README.md`](../systemd/README.md) before enabling the unit.

`SAGEFS_VM_USE_PACKAGES=1 contrib/systemd/test-systemd-vm.sh` builds and
installs these packages in the disposable systemd VM, then verifies the
package unit through a real SageFS boot and tmpfs fallback.
