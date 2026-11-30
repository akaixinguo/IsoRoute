import os, sys, shutil, re

current_dir = os.path.dirname(os.path.abspath(__file__))
config_path = os.path.join(current_dir, "config")
daemon_example_path = current_dir + "/example_file/daemons.example"
frr_example_path = current_dir + "/example_file/frr.conf.example"
vty_example_path = current_dir + "/example_file/vtysh.conf.example"

PlaneNum = int(sys.argv[1])
SatPerPlane = int(sys.argv[2])

for i in range(1, PlaneNum + 1):
    for j in range(1, SatPerPlane + 1):
        print("gen frr config for S", i, "_", j)
        conf_path = config_path + "/S" + str(i) + "_" + str(j) + "/frr"
        veth_path = config_path + "/S" + str(i) + "_" + str(j) + "/veth_ip.conf"
        Sat_id = "10." + str(i) + "." + str(j) + "." + "1"
        Sat_veth = None
        with open(veth_path, "r", encoding="utf-8") as file:
            data = file.read()
            Sat_veth = re.findall(r"vS\d+_\d+_S\d+_\d+", data)

        os.makedirs(conf_path, exist_ok=True)

        shutil.copy(daemon_example_path, conf_path + "/daemons")
        shutil.copy(frr_example_path, conf_path + "/frr.conf")
        shutil.copy(vty_example_path, conf_path + "/vtysh.conf")

        with open(conf_path + "/frr.conf", "r", encoding="utf-8") as file:
            data = file.read()
            data = data.replace("10.1.1.1", Sat_id)
            if Sat_veth is not None:
                data = data.replace("vS1_x", Sat_veth[0])
                data = data.replace("vS2_x", Sat_veth[1])
                data = data.replace("vS3_x", Sat_veth[2])
                data = data.replace("vS4_x", Sat_veth[3])

        with open(conf_path + "/frr.conf", "w", encoding="utf-8") as file:
            file.write(data)

print("======config file write done!========")
