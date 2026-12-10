# EC2 fleet classes. flake.nix builds nixosConfigurations.ec2-<class> from
# each entry, applying idleMinutes and maxHours to ec2Fleet and importing
# module on top of the base. The remaining fields are for the launcher.
# reboot = true (absent means false) deploys the class with
# switch-to-configuration boot, reboots the box, and waits for a new boot id
# instead of switching in place. cache = true (absent means false) enables the
# fleet S3 cache mount on the box (ec2Fleet.s3Cache.enable). spotFallbackTypes
# (absent means none) are the types a spot launch offers beside the class's own:
# each region's one EC2 Fleet request offers every one of these types in every
# zone of the region offering it, and the fleet's price-capacity-optimized
# allocation picks the pool, so the list's order does not matter. An on-demand
# launch uses the class's own type alone.
{
  commonframe-gate = {
    instanceType = "c8a.4xlarge";
    diskGb = 200;
    spot = true;
    cache = true;
    idleMinutes = 5;
    maxHours = 24;
    module = ./classes/commonframe-gate.nix;
  };

  orrery-gate = {
    # 64 real AMD cores in each type, all offered together in each spot request;
    # EC2 Fleet picks the pool with the deepest capacity for its price. c8a.16xlarge
    # spot was reclaimed a median 11 minutes after launch in December 2026. The box
    # never falls back to on-demand.
    instanceType = "m8a.16xlarge";
    spotFallbackTypes = ["r8a.16xlarge" "c7a.16xlarge" "m7a.16xlarge" "r7a.16xlarge" "c8a.16xlarge"];
    diskGb = 200;
    spot = true;
    cache = true;
    idleMinutes = 10;
    maxHours = 24;
    module = ./classes/orrery-gate.nix;
  };

  halmasuit-lab = {
    instanceType = "g4dn.xlarge";
    diskGb = 100;
    spot = true;
    reboot = true;
    idleMinutes = 30;
    maxHours = 4;
    module = ./classes/halmasuit-lab.nix;
  };

  commonframe-gpu = {
    instanceType = "g4dn.2xlarge";
    diskGb = 200;
    spot = true;
    cache = true;
    idleMinutes = 5;
    maxHours = 12;
    reboot = true;
    module = ./classes/commonframe-gpu.nix;
  };

  muniment-runner = {
    instanceType = "c8a.16xlarge";
    diskGb = 400;
    spot = false;
    idleMinutes = 60;
    maxHours = 48;
    module = ./classes/muniment-runner.nix;
  };
}
