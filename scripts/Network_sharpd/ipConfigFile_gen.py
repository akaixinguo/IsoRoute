import sys, os

current_dir = os.path.dirname(os.path.abspath(__file__))
config_path = os.path.join(current_dir, "config")

PlaneNum = int(sys.argv[1])
SatPerPlane = int(sys.argv[2])
print(PlaneNum, SatPerPlane)


def get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface):
    ip = None
    if all(0 < i < 2**7 for i in (sat_1_i, sat_1_j, sat_2_i, sat_2_j)):
        ip = (
            sat_1_i << (32 - 7)
            | sat_1_j << (32 - 15)
            | sat_2_i << (32 - 22)
            | sat_2_j << 2
        )
        if interface == 1 or interface == 2:
            ip = ip + 1
        elif interface == 3 or interface == 4:
            ip = ip + 2
        return ip
    else:
        print("i,j out of range!")
        return ip


def get_ip_string(ip, mask=30):
    binary_ip = "{:032b}".format(ip)
    octets = [binary_ip[i : i + 8] for i in range(0, 32, 8)]
    ip_string = ".".join(str(int(octet, 2)) for octet in octets)
    return ip_string + "/" + str(mask)


def get_ip(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface):
    ip = get_ip_numerical(sat_1_i, sat_1_j, sat_2_i, sat_2_j, interface)
    ip = get_ip_string(ip)
    return ip


def config_Sat_IP(i, j, PN, SN):
    veth_name = [None, None, None, None]
    veth_ip = []
    if j == SN:
        veth_name[0] = "vS" + str(i) + "_" + str(j) + "_S" + str(i) + "_" + "1"
        veth_ip.append(get_ip(i, j, i, 1, 1))
    else:
        veth_name[0] = (
            "vS" + str(i) + "_" + str(j) + "_S" + str(i) + "_" + str(j + 1)
        )
        veth_ip.append(get_ip(i, j, i, j + 1, 1))
    if i == PN:
        veth_name[1] = "vS" + str(i) + "_" + str(j) + "_S" + "1" + "_" + str(j)
        veth_ip.append(get_ip(i, j, 1, j, 2))
    else:
        veth_name[1] = (
            "vS" + str(i) + "_" + str(j) + "_S" + str(i + 1) + "_" + str(j)
        )
        veth_ip.append(get_ip(i, j, i + 1, j, 2))
    if j == 1:
        veth_name[2] = (
            "vS" + str(i) + "_" + str(j) + "_S" + str(i) + "_" + str(SN)
        )
        veth_ip.append(get_ip(i, SN, i, j, 3))
    else:
        veth_name[2] = (
            "vS" + str(i) + "_" + str(j) + "_S" + str(i) + "_" + str(j - 1)
        )
        veth_ip.append(get_ip(i, j - 1, i, j, 3))
    if i == 1:
        veth_name[3] = (
            "vS" + str(i) + "_" + str(j) + "_S" + str(PN) + "_" + str(j)
        )
        veth_ip.append(get_ip(PN, j, i, j, 4))
    else:
        veth_name[3] = (
            "vS" + str(i) + "_" + str(j) + "_S" + str(i - 1) + "_" + str(j)
        )
        veth_ip.append(get_ip(i - 1, j, i, j, 4))
    return veth_name, veth_ip


for i in range(1, PlaneNum + 1):
    for j in range(1, SatPerPlane + 1):
        path = config_path + "/S" + str(i) + "_" + str(j)

        if not os.path.isdir(path):
            os.makedirs(path, exist_ok=True)
        print("Writting..." + path)
        with open(path + "/veth_ip.conf", "w", encoding="utf-8") as f:
            veth_name, veth_ip = config_Sat_IP(i, j, PlaneNum, SatPerPlane)
            for index in range(0, 4):
                f.write(veth_name[index] + " " + veth_ip[index] + "\n")
                print(veth_name[index] + " " + veth_ip[index])
