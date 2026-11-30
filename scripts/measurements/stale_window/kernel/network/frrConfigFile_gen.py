import os
import re
import shutil
import sys

current_dir = os.path.dirname(os.path.abspath(__file__))
config_path = sys.argv[3] if len(sys.argv) >= 4 else os.path.join(current_dir, "config")
example_dir = os.path.join(current_dir, "example_file")
daemon_example_path = os.path.join(example_dir, "daemons.example")
frr_example_path = os.path.join(example_dir, "frr.conf.example")
vty_example_path = os.path.join(example_dir, "vtysh.conf.example")

plane_num = int(sys.argv[1])
sat_per_plane = int(sys.argv[2])

for plane in range(1, plane_num + 1):
    for sat in range(1, sat_per_plane + 1):
        conf_path = os.path.join(config_path, f"S{plane}_{sat}", "frr")
        veth_path = os.path.join(config_path, f"S{plane}_{sat}", "veth_ip.conf")
        sat_id = f"10.{plane}.{sat}.1"
        with open(veth_path, "r", encoding="utf-8") as file:
            sat_veth = re.findall(r"vS\d+_\d+_S\d+_\d+", file.read())

        os.makedirs(conf_path, exist_ok=True)
        shutil.copy(daemon_example_path, os.path.join(conf_path, "daemons"))
        shutil.copy(frr_example_path, os.path.join(conf_path, "frr.conf"))
        shutil.copy(vty_example_path, os.path.join(conf_path, "vtysh.conf"))

        with open(os.path.join(conf_path, "frr.conf"), "r", encoding="utf-8") as file:
            data = file.read()
        data = data.replace("10.1.1.1", sat_id)
        if sat_veth:
            data = data.replace("vS1_x", sat_veth[0])
            data = data.replace("vS2_x", sat_veth[1])
            data = data.replace("vS3_x", sat_veth[2])
            data = data.replace("vS4_x", sat_veth[3])
        with open(os.path.join(conf_path, "frr.conf"), "w", encoding="utf-8") as file:
            file.write(data)

print("kernel FRR config generation done")
