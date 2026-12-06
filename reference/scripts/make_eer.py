"""Generate the EER diagram (crow's foot notation) with Graphviz."""
import subprocess, sys

# entity -> list of (attribute, key marker)
E = {
 "AGENCY": [("agency_id","PK"),("agency_name",""),("due_days","")],
 "PARAMETER": [("parameter_id","PK"),("parameter_code",""),("parameter_name",""),("max_hold_hours","")],
 "SURCHARGE_RATE": [("rate_id","PK"),("agency_id","FK"),("parameter_id","FK"),("effective_from, effective_to",""),("rate_per_lb, threshold_mg_l","")],
 "CLIENT": [("client_id","PK"),("client_name",""),("industry","")],
 "FACILITY": [("facility_id","PK"),("client_id","FK"),("agency_id","FK"),("facility_name",""),("permit_number, permit_expires",""),("samples_per_month",""),("status","")],
 "EMPLOYEE": [("employee_id","PK"),("full_name, email",""),("job_role {ANALYST, ENGINEER, MANAGER}",""),("db_username",""),("status","")],
 "ENGINEER": [("employee_id","PK,FK"),("pe_license_no",""),("pe_license_expires","")],
 "LAB": [("lab_id","PK"),("lab_name",""),("cert_number",""),("cert_expires","")],
 "LAB_RESULT": [("result_id","PK"),("lab_id","FK"),("lab_report_no, report_version",""),("facility_id","FK"),("parameter_id","FK"),("collected_at, analyzed_at",""),("received_date",""),("result_mg_l",""),("qa_status",""),("entered_by","FK")],
 "MONTHLY_FLOW": [("flow_id","PK"),("facility_id","FK"),("flow_month",""),("supply_hcf, deduct_hcf",""),("entered_by","FK")],
 "STATEMENT": [("statement_id","PK"),("facility_id","FK"),("statement_year, revision_no",""),("revises_statement_id","FK"),("revision_reason",""),("status, due_date",""),("total_amount",""),("prepared_by","FK"),("approved_by","FK"),("issued_at","")],
 "STATEMENT_LINE": [("line_id","PK"),("statement_id","FK"),("flow_month",""),("parameter_id","FK"),("rate_id","FK"),("flow_mg, avg_conc_mg_l",""),("samples_used",""),("threshold_snapshot, rate_snapshot",""),("line_amount","")],
 "STATEMENT_STATUS_HISTORY": [("history_id","PK"),("statement_id","FK"),("old_status, new_status",""),("changed_by","FK"),("db_user, changed_at","")],
}
ASSOC = {"LAB_RESULT","STATEMENT_LINE"}
GROUP = {
 "P1": ["AGENCY","PARAMETER","SURCHARGE_RATE","CLIENT","FACILITY"],
 "P2": ["LAB","LAB_RESULT","MONTHLY_FLOW"],
 "P3": ["STATEMENT","STATEMENT_LINE","STATEMENT_STATUS_HISTORY"],
 "STAFF": ["EMPLOYEE","ENGINEER"],
}
HEAD = {"P1":"#DCE8F5","P2":"#E3F1E1","P3":"#F6E7D6","STAFF":"#ECE6F5"}
color_of = {e:HEAD[g] for g,es in GROUP.items() for e in es}

def node(name):
    rows = "".join(
        f'<tr><td align="left" width="38"><font point-size="9" color="#555555">{k or " "}</font></td>'
        f'<td align="left">{"<u>"+a+"</u>" if "PK" in k else a}</td></tr>' for a,k in E[name])
    sub = '<tr><td colspan="2"><font point-size="8" color="#555555">associative entity</font></td></tr>' if name in ASSOC else ''
    return (f'"{name}" [label=<<table border="1" cellborder="0" cellspacing="0" cellpadding="3" color="#444444">'
            f'<tr><td colspan="2" bgcolor="{color_of[name]}"><b>{name}</b></td></tr>{sub}{rows}</table>>];')

# (parent, child, parent_end, child_end, label)
# ends: one = ||, zone = o|, many = |<, zmany = o<
END = {"one":"teetee","zone":"teeodot","many":"crowtee","zmany":"crowodot"}
R = [
 ("AGENCY","SURCHARGE_RATE","one","zmany","sets"),
 ("PARAMETER","SURCHARGE_RATE","one","zmany","priced by"),
 ("CLIENT","FACILITY","one","many","operates"),
 ("AGENCY","FACILITY","one","zmany","permits"),
 ("LAB","LAB_RESULT","one","zmany","reports"),
 ("EMPLOYEE","LAB_RESULT","one","zmany","enters"),
 ("FACILITY","LAB_RESULT","one","zmany","sampled at"),
 ("PARAMETER","LAB_RESULT","one","zmany","measured as"),
 ("FACILITY","MONTHLY_FLOW","one","zmany","reports"),
 ("EMPLOYEE","MONTHLY_FLOW","one","zmany","enters"),
 ("FACILITY","STATEMENT","one","zmany","billed in"),
 ("EMPLOYEE","STATEMENT","one","zmany","prepares"),
 ("ENGINEER","STATEMENT","zone","zmany","approves"),
 ("STATEMENT","STATEMENT","zone","zone","revises"),
 ("STATEMENT","STATEMENT_LINE","one","many","contains"),
 ("PARAMETER","STATEMENT_LINE","one","zmany","charged as"),
 ("SURCHARGE_RATE","STATEMENT_LINE","one","zmany","snapshot of"),
 ("STATEMENT","STATEMENT_STATUS_HISTORY","one","many","logged in"),
 ("EMPLOYEE","STATEMENT_STATUS_HISTORY","zone","zmany","changes"),
]

out = ['digraph EER {',
 'graph [rankdir=LR, splines=spline, nodesep=0.45, ranksep=0.9, fontname="Helvetica", pad=0.4,'
 ' label=<<b>Enviro Flow Surcharge Compliance - EER diagram (crow\'s foot)</b><br/>'
 '<font point-size="10">Header colour: blue = P1 setup and reference, green = P2 data intake, orange = P3 statements, purple = staff. d = disjoint subtype; single line = partial (not every employee is an engineer).'
 '</font>>, labelloc=t, fontsize=16];',
 'node [shape=plaintext, fontname="Helvetica", fontsize=10];',
 'edge [dir=both, color="#444444", fontname="Helvetica", fontsize=9, fontcolor="#333333"];']
out += [node(n) for n in E]
for p,c,pe,ce,lab in R:
    out.append(f'"{p}" -> "{c}" [arrowtail={END[pe]}, arrowhead={END[ce]}, xlabel="{lab}"];')
# specialization: EMPLOYEE -> ENGINEER (disjoint, partial = single line)
out.append('d_emp [shape=circle, label="d", width=0.3, fixedsize=true, fontsize=11];')
out.append('"EMPLOYEE" -> d_emp [dir=none];')
out.append('d_emp -> "ENGINEER" [dir=forward, arrowhead=none];')
out.append('}')
open("eer.dot","w").write("\n".join(out))
subprocess.run(["dot","-Tpng","-Gdpi=130","eer.dot","-o","EER_diagram.png"],check=True)
subprocess.run(["dot","-Tsvg","eer.dot","-o","EER_diagram.svg"],check=True)
print("ok")
