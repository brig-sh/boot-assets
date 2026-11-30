// SPDX-License-Identifier: GPL-2.0

//! Example driver for EXTRA_SRC. It logs one line at boot, which is how a
//! booted variant shows that the staged source is in the kernel.

use kernel::prelude::*;

module! {
    type: ExampleHello,
    name: "example_hello",
    authors: ["NOFire AI"],
    description: "Example driver built in through EXTRA_SRC",
    license: "GPL",
}

struct ExampleHello;

impl kernel::Module for ExampleHello {
    fn init(_module: &'static ThisModule) -> Result<Self> {
        pr_info!("built in\n");
        Ok(ExampleHello)
    }
}
