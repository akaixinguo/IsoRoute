import os, sys, shutil

current_dir = os.path.dirname(os.path.abspath(__file__))
config_path = os.path.join(current_dir, "config")
bird_example_path = os.path.join(current_dir, "example_file", "bird.conf.example")

PlaneNum = int(sys.argv[1])
SatPerPlane = int(sys.argv[2])

for i in range(1, PlaneNum + 1):
    for j in range(1, SatPerPlane + 1):
        conf_path = os.path.join(config_path, f"S{i}_{j}", "bird")
        veth_path = os.path.join(config_path, f"S{i}_{j}", "veth_ip.conf")
        Sat_id = f"10.{i}.{j}.1"

        veth_names = []
        with open(veth_path, "r", encoding="UTF-8") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split()
                if parts:
                    veth_names.append(parts[0])

        if not os.path.isdir(conf_path):
            os.makedirs(conf_path, exist_ok=True)

        shutil.copy(bird_example_path, os.path.join(conf_path, "bird.conf"))

        conf_file = os.path.join(conf_path, "bird.conf")
        if not os.path.exists(conf_file):
            f = open(conf_file, "x")
            f.close()
        else:
            with open(conf_file, "r", encoding="UTF-8") as f:
                data = f.read()

            data = data.replace("10.1.1.1", Sat_id)

            if len(veth_names) >= 4:
                data = data.replace("vS1_x", veth_names[0])
                data = data.replace("vS2_x", veth_names[1])
                data = data.replace("vS3_x", veth_names[2])
                data = data.replace("vS4_x", veth_names[3])

            with open(conf_file, "w", encoding="UTF-8") as f:
                f.write(data)

print("======config file write done!========")
