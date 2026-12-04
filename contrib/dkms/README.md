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

The `sagefs.ko` produced by DKMS lands under
`/lib/modules/<kver>/updates/dkms/` (or the configured DKMS destination) and
can be used with the systemd unit in [`../systemd/`](../systemd/README.md).
The source must be installed under `/usr/src/<package>-<version>` for DKMS;
the commands above copy only the three build inputs, not the generated build
artifacts.

DKMS cannot be exercised without root. Test the configuration in a disposable
VM or host where installing kernel modules is acceptable. If the build fails,
check that the running kernel's headers are installed at
`/lib/modules/$(uname -r)/build`.
